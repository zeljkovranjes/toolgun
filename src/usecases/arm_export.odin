// The Arm Retargeter's export (the library's ExportWithReportAsync,
// VmdlSetupTransaction and HandWeaponExport), with what the library did at game
// time baked into stock assets: a hands model with the retargeted clips and
// a hands graph; per weapon an owner model whose clips carry the weapon's
// tracks and the retargeted arms, its graph (the weapon's own copied, or a
// generated action graph) and a prefab bonemerging the hands onto it.
package usecases

import "core:crypto/sha2"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"

import "../domain"
import "../formats/dmx"
import "../formats/kv3"
import "../formats/model"
import "../formats/resource"
import "../formats/vmdl"
import "../jsondoc"

// One file the export writes, its bytes ready.
Arm_Output :: struct {
	path: string,
	data: []byte,
}

@(private)
Arm_Files :: struct {
	outputs: [dynamic]Arm_Output,
}

@(private)
arm_put :: proc(f: ^Arm_Files, path: string, data: []byte) {
	for &o in f.outputs {
		if o.path == path {
			o.data = data
			return
		}
	}
	append(&f.outputs, Arm_Output{path, data})
}

@(private)
arm_put_text :: proc(f: ^Arm_Files, path, text: string) {
	arm_put(f, path, transmute([]byte)strings.clone(text))
}

// The first 16 hex digits of SHA-256(text): the library's ContentKey.
arm_content_key :: proc(data: []byte, allocator := context.allocator) -> string {
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, data)
	digest: [32]byte
	sha2.final(&h, digest[:])
	hex := "0123456789abcdef"
	out := make([]byte, 16, allocator)
	for i in 0 ..< 8 {
		out[2 * i], out[2 * i + 1] = hex[digest[i] >> 4], hex[digest[i] & 15]
	}
	return string(out)
}

// A content-keyed DMX file name: <name>_<key>.dmx, and an x after a key that
// ends in a digit. s&box's resource compiler reads the number that ends a
// DMX's name and crashes compiling a clip from some (…_4133930924.dmx,
// …_2147483647.dmx), so no keyed name ends in one.
arm_keyed_dmx :: proc(name: string, content: []byte, allocator := context.allocator) -> string {
	key := arm_content_key(content, context.temp_allocator)
	last := key[len(key) - 1]
	return strings.concatenate({name, "_", key, last >= '0' && last <= '9' ? "x" : "", ".dmx"}, allocator)
}

// Letters, digits, _ and - kept, the rest _, trimmed of _ (SafeName).
arm_safe_name :: proc(name: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for c in name {
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		strings.write_rune(&b, ok ? c : '_')
	}
	out := strings.trim(strings.to_string(b), "_")
	return out != "" ? out : "animation"
}

// The library's SourceKey: the file's safe stem and a key of its path.
arm_source_key :: proc(path: string, allocator := context.allocator) -> string {
	clean, _ := strings.replace_all(path, `\`, "/", context.temp_allocator)
	key := arm_content_key(transmute([]byte)strings.to_lower(clean, context.temp_allocator), context.temp_allocator)
	return strings.concatenate({arm_safe_name(filepath.stem(filepath.base(path)), context.temp_allocator), "_", key[:8]}, allocator)
}

// A clip and the file it is from.
Arm_Named :: struct {
	path, clip: string,
}

// The names clips get in the model whose text is given: each its own, with its
// file's before it where two would be the same. One the model has from before,
// under the name with the path's key in it, keeps that: its graph knows it.
arm_clip_names :: proc(clips: []Arm_Named, model: string, allocator := context.allocator) -> []string {
	temp := context.temp_allocator
	lower :: proc(s: string) -> string {
		return strings.to_lower(s, context.temp_allocator)
	}
	own := make([]string, len(clips), temp)
	times := make(map[string]int, len(clips), temp)
	for c, i in clips {
		// Blender writes Armature|Fire.
		own[i] = arm_safe_name(c.clip[strings.last_index_byte(c.clip, '|') + 1:], temp)
		times[lower(own[i])] += 1
	}
	taken := make(map[string]bool, len(clips), temp)
	taken["bindpose"] = true
	names := make([]string, len(clips), allocator)
	for c, i in clips {
		stem := own[i]
		if times[lower(stem)] > 1 {
			stem = strings.concatenate({arm_safe_name(filepath.stem(filepath.base(c.path)), temp), "_", arm_safe_name(c.clip, temp)}, temp)
		}
		if old := strings.concatenate({arm_source_key(c.path, temp), "_", arm_safe_name(c.clip, temp)}, temp); strings.contains(model, strings.concatenate({`"`, old, `"`}, temp)) {
			stem = old
		}
		name := stem
		for n := 2; taken[lower(name)]; n += 1 {
			name = fmt.tprintf("%s_%d", stem, n)
		}
		taken[lower(name)] = true
		names[i] = strings.clone(name, allocator)
	}
	return names
}

// Where a source's weapon goes beside the hands model. In lower case: s&box
// asks for a model's materials so, and on Linux finds them in no other folder.
@(private)
arm_weapon_folder :: proc(output_model, source, identity: string, allocator := context.allocator) -> string {
	name := strings.last_index_byte(output_model, '/') + 1
	own := strings.concatenate({output_model[name:len(output_model) - 5], "_weapons/", arm_source_key(source, context.temp_allocator), "/", identity}, context.temp_allocator)
	return strings.concatenate({output_model[:name], strings.to_lower(own, context.temp_allocator)}, allocator)
}

// A .NET Guid's text of the first 16 bytes of SHA-256(text), as the library
// makes its stable identifiers.
arm_guid :: proc(text: string, allocator := context.allocator) -> string {
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, transmute([]byte)text)
	digest: [32]byte
	sha2.final(&h, digest[:])
	order := [16]int{3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15}
	hex := "0123456789abcdef"
	out := make([]byte, 36, allocator)
	o := 0
	for k, i in order {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			out[o] = '-'
			o += 1
		}
		out[o], out[o + 1] = hex[digest[k] >> 4], hex[digest[k] & 15]
		o += 2
	}
	return string(out)
}

// A rig and clip in a model's source units: centimetres over (2.54 times its
// scale), its roots turned half round when its mirrors turn it.
@(private)
Export_Space :: struct {
	factor: f32,
	turn:   bool,
}

@(private)
export_local :: proc(space: Export_Space, x: domain.Arm_XForm, root: bool) -> domain.Arm_XForm {
	out := domain.Arm_XForm{x.pos * space.factor, x.rot}
	if root && space.turn {
		half := domain.arm_axis_angle({0, 0, 1}, math.PI)
		out.pos = domain.arm_rotate(half, out.pos)
		out.rot = domain.arm_normalize_q(half * x.rot)
	}
	return out
}

@(private)
export_space_of :: proc(doc: ^kv3.Document) -> (space: Export_Space, error: string) {
	scale, turn := vmdl.model_scale_and_turn(doc)
	if !(scale > 0) || math.is_inf(scale) {
		return {}, "Target model has an unsupported scale modifier."
	}
	return {f32(1 / (2.54 * scale)), turn}, ""
}

@(private)
export_skeleton :: proc(rig: domain.Arm_Skeleton, space: Export_Space, allocator := context.allocator) -> model.Skeleton {
	bones := make([]model.Bone, len(rig.bones), allocator)
	for b, i in rig.bones {
		x := export_local(space, b.rest, b.parent < 0)
		bones[i] = {name = b.name, parent = b.parent, rest = {x.pos, x.rot, {1, 1, 1}}}
	}
	return {bones = bones, up_axis = .Z, unit_meters = 0.01, unit_stated = true}
}

@(private)
export_clip :: proc(rig: domain.Arm_Skeleton, clip: domain.Arm_Clip, space: Export_Space, name: string, allocator := context.allocator) -> model.Clip {
	n := len(rig.bones)
	out := model.Clip {
		name         = name,
		fps          = clip.fps,
		frames       = clip.frames,
		bone_count   = n,
		translations = make([][3]f32, clip.frames * n, allocator),
		rotations    = make([]quaternion128, clip.frames * n, allocator),
		scales       = make([][3]f32, clip.frames * n, allocator),
	}
	for f in 0 ..< clip.frames {
		for b, i in rig.bones {
			x := export_local(space, clip.locals[f * n + i], b.parent < 0)
			out.translations[f * n + i] = x.pos
			out.rotations[f * n + i] = x.rot
			out.scales[f * n + i] = {1, 1, 1}
		}
	}
	return out
}

@(private)
rest_clip :: proc(rig: domain.Arm_Skeleton, allocator := context.allocator) -> domain.Arm_Clip {
	return {name = "bindPose", fps = 30, frames = 1, locals = domain.arm_rest_locals(rig, allocator)}
}

@(private)
write_arm_dmx :: proc(rig: domain.Arm_Skeleton, clip: domain.Arm_Clip, space: Export_Space, name: string, excluded: []bool = nil, model_skeleton := false) -> []byte {
	skeleton := export_skeleton(rig, space, context.temp_allocator)
	c := export_clip(rig, clip, space, name, context.temp_allocator)
	return dmx.write_animation(skeleton, c, name, .Text, options = {forward_parity = 1, excluded = excluded, model_skeleton = model_skeleton})
}

// ---- the request ---------------------------------------------------------------------------------

Arm_Source_Request :: struct {
	path:    string,
	// Exact sequence names; empty selects all.
	clips:   []string,
	mapping: []Arm_Named_Hand,
	palms:   domain.Palm_Frames,
	// The graph a weapon plays when its model does not name it (a prefab
	// assigns it): a .vanmgrph or .ag; "" for the model's own.
	graph:   string,
}

Arm_Convert_Request :: struct {
	target:                    string,
	target_mapping:            []Arm_Named_Hand,
	target_palms:              domain.Palm_Frames,
	sources:                   []Arm_Source_Request,
	// The project's Assets folder the output goes in.
	assets:                    string,
	output_model:              string,
	fps:                       f32,
	dry_run:                   bool,
	auto_configure_anim_graph: bool,
	backup:                    bool,
	weapon_compatible:         bool,
	preserve_source_tracks:    bool,
	motion:                    domain.Hand_Motion_Options,
	// The graph system generated graphs use; None follows the library (a
	// source weapon's own, else the target's).
	graph_system:              Arm_Graph_System,
	engine_path:               string,
}

arm_default_request :: proc() -> Arm_Convert_Request {
	return {
		fps = 30,
		output_model = ARM_DEFAULT_OUTPUT,
		auto_configure_anim_graph = true,
		backup = true,
		preserve_source_tracks = true,
		motion = domain.HAND_MOTION_DEFAULTS,
	}
}

Arm_Result_Clip :: struct {
	source:   string,
	name:     string,
	frames:   int,
	fps:      f32,
	sequence: string,
	notes:    []string,
}

Arm_Bundle_Kind :: enum u8 {
	// The weapon's own graph, copied onto an owner whose clips are baked.
	Copied_Graph,
	// An action graph made for a weapon without one.
	Generated_Graph,
}

Arm_Bundle :: struct {
	kind:       Arm_Bundle_Kind,
	source:     string,
	model:      string,
	graph:      string,
	graph2:     bool,
	prefab:     string,
	actions:    []string,
	sequences:  int,
	view_origin: [3]f32,
	// What could not be baked exactly (blends of non-linear parts).
	notes:      []string,
	// What keeps the weapon from playing: each asset its copied graph names
	// that neither the output, the project nor the install holds.
	warnings:   []string,
}

Arm_Convert_Result :: struct {
	dry_run:      bool,
	target_model: string,
	output_model: string,
	clips:        []Arm_Result_Clip,
	changes:      []string,
	backup:       string,
	bundles:      []Arm_Bundle,
	files:        []string,
	import_notes: []string,
}

// What stops a conversion: an error code as the library's API gives them,
// its message, and for mapping_required the rig to review.
Arm_Failure :: struct {
	code:    string,
	message: string,
	input:   string,
	rig:     domain.Arm_Skeleton,
	mapping: domain.Hand_Mapping,
}

@(private)
fail :: proc(code, message: string) -> Arm_Failure {
	return {code = code, message = message}
}

// Checks a request as the library's API does; "" when it is fine.
arm_check_request :: proc(r: Arm_Convert_Request) -> string {
	if !(r.fps >= 1 && r.fps <= 240) {
		return "fps must be between 1 and 240."
	}
	if strings.trim_space(r.target) == "" {
		return "target is required."
	}
	if strings.trim_space(r.output_model) == "" {
		return "outputModel is required."
	}
	if _, e := vmdl.normalize_asset_path(r.output_model, ".vmdl", context.temp_allocator); e != "" {
		return e
	}
	if len(r.sources) < 1 || len(r.sources) > 64 {
		return "Supply 1 to 64 sources."
	}
	if o, given := r.motion.weapon_space_offset.?; given && !domain.arm_finite3(o) {
		return "weaponSpaceOffset must contain finite coordinates."
	}
	check_q :: proc(q: quaternion128) -> bool {
		l := q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w
		return domain.arm_finite(l) && abs(l - 1) <= 0.01
	}
	if q, given := r.motion.wrist_travel_basis.?; given && !check_q(q) {
		return "Quaternion values must be finite and normalized."
	}
	for side in domain.Hand_Side {
		if q, given := r.target_palms[side].?; given && !check_q(q) {
			return "Quaternion values must be finite and normalized."
		}
	}
	for src in r.sources {
		if strings.trim_space(src.path) == "" {
			return "source.path is required."
		}
		for side in domain.Hand_Side {
			if q, given := src.palms[side].?; given && !check_q(q) {
				return "Quaternion values must be finite and normalized."
			}
		}
		for c, i in src.clips {
			if strings.trim_space(c) == "" {
				return "clips must contain distinct, nonempty sequence names, or []."
			}
			for other in src.clips[:i] {
				if strings.equal_fold(other, c) {
					return "clips must contain distinct, nonempty sequence names, or []."
				}
			}
		}
	}
	return ""
}

// ---- convert ----------------------------------------------------------------------------------------

// Bakes every selected clip onto the target and, unless it is a dry run,
// writes the hands model, its clips and graph, and per weapon its owner,
// graph and prefab. Nothing is written when anything fails; a replaced file
// is backed up.
arm_convert :: proc(s: Services, request: Arm_Convert_Request, progress: ^Arm_Progress = nil, allocator := context.allocator) -> (result: Arm_Convert_Result, failure: Arm_Failure) {
	context.allocator = allocator
	if e := arm_check_request(request); e != "" {
		return {}, fail("invalid_request", e)
	}
	project := request.assets != "" ? filepath.dir(request.assets) : ""
	arm_stage(progress, "loading target")
	target, target_error := arm_open_target(s, request.target, request.engine_path, project)
	if target_error != "" {
		return {}, fail("operation_failed", target_error)
	}
	if request.target_mapping != nil {
		m, e := arm_mapping_from_names(target.rig, request.target_mapping)
		if e != "" {
			return {}, fail("invalid_request", e)
		}
		target.mapping = m
	}
	for side in domain.Hand_Side {
		if q, given := request.target_palms[side].?; given {
			target.palms[side] = q
		}
	}
	if target.mapping.needs_review {
		return {}, {"mapping_required", "Mapping requires review: target", request.target, target.rig, target.mapping}
	}
	sources := make([dynamic]Arm_Source)
	selections := make([dynamic][]int)
	total := 0
	for input in request.sources {
		arm_stage(progress, strings.concatenate({"loading source: ", input.path}, context.temp_allocator))
		source, e := arm_open_source(s, input.path, request.engine_path, input.graph, project)
		if e != "" {
			return {}, fail("operation_failed", e)
		}
		if input.mapping != nil {
			m, map_error := arm_mapping_from_names(source.rig, input.mapping)
			if map_error != "" {
				return {}, fail("invalid_request", map_error)
			}
			source.mapping = m
		}
		for side in domain.Hand_Side {
			if q, given := input.palms[side].?; given {
				source.palms[side] = q
			}
		}
		if source.mapping.needs_review {
			return {}, {"mapping_required", strings.concatenate({"Mapping requires review: ", input.path}), input.path, source.rig, source.mapping}
		}
		if request.weapon_compatible {
			if e = arm_weapon_problem(source, target.rig, target.mapping); e != "" {
				return {}, fail("operation_failed", e)
			}
		}
		selected := make([dynamic]int)
		if len(input.clips) == 0 {
			for _, i in source.clips {
				append(&selected, i)
			}
		} else {
			for name in input.clips {
				found := -1
				for c, i in source.clips {
					if c.name == name {
						found = i
					}
				}
				if found < 0 {
					return {}, fail("invalid_request", fmt.aprintf("Unknown clip '%s' in %s", name, input.path))
				}
				append(&selected, found)
			}
		}
		if len(selected) == 0 {
			return {}, fail("invalid_request", strings.concatenate({"Source contains no animation clips: ", input.path}))
		}
		total += len(selected)
		append(&sources, source)
		append(&selections, selected[:])
	}
	if total > 256 {
		return {}, fail("invalid_request", "Select at most 256 clips per job.")
	}
	arm_progress_total(progress, total)
	baked := make([dynamic]Arm_Baked)
	profiles := make([]domain.Hand_Profile, len(sources))
	for &source, k in sources {
		profile, e := arm_calibrate(source, target)
		if e != "" {
			return {}, fail("operation_failed", e)
		}
		profiles[k] = profile
		for index in selections[k] {
			if arm_cancelled(progress) {
				return {}, fail("cancelled", "Cancelled.")
			}
			arm_stage(progress, strings.concatenate({"baking: ", source.clips[index].name}, context.temp_allocator))
			b, bake_error := arm_bake(s, source, index, target, &profiles[k], request.motion, request.fps)
			if bake_error != "" {
				return {}, fail("operation_failed", fmt.aprintf("%s, %s: %s", filepath.base(source.path), source.clips[index].name, bake_error))
			}
			b.source_index = k
			append(&baked, b)
			arm_progress_step(progress)
		}
	}
	clips := make([]Arm_Result_Clip, len(baked))
	for b, i in baked {
		clips[i] = {sources[b.source_index].path, b.original.name, b.baked.frames, b.baked.fps, "", b.notes}
	}
	result.clips = clips
	result.target_model = target.kind == .Model ? target.asset : target.path
	result.output_model = request.output_model
	result.import_notes = target.notes
	if request.dry_run {
		result.dry_run = true
		return
	}
	arm_stage(progress, "exporting and validating")
	return arm_export(s, request, &target, sources[:], profiles, baked[:], result)
}

// ---- progress --------------------------------------------------------------------------------------

// Where a running conversion is, for a window reading it from another thread
// while arm_convert runs: its stage, clips baked of those selected, and a
// cancel that stops it between clips.
Arm_Progress :: struct {
	lock:         sync.Mutex,
	stage_buffer: [256]byte,
	stage_length: int,
	done, total:  int,
	cancelled:    bool,
}

// The stage (copied with allocator) and clips baked of those selected.
arm_progress_read :: proc(p: ^Arm_Progress, allocator := context.allocator) -> (stage: string, done, total: int) {
	sync.mutex_lock(&p.lock)
	stage = strings.clone(string(p.stage_buffer[:p.stage_length]), allocator)
	sync.mutex_unlock(&p.lock)
	return stage, sync.atomic_load(&p.done), sync.atomic_load(&p.total)
}

arm_progress_cancel :: proc(p: ^Arm_Progress) {
	sync.atomic_store(&p.cancelled, true)
}

@(private)
arm_stage :: proc(p: ^Arm_Progress, stage: string) {
	if p == nil {
		return
	}
	sync.mutex_lock(&p.lock)
	n := min(len(stage), len(p.stage_buffer))
	// Cut at a whole UTF-8 character.
	for n < len(stage) && n > 0 && stage[n] & 0xC0 == 0x80 {
		n -= 1
	}
	copy(p.stage_buffer[:], stage[:n])
	p.stage_length = n
	sync.mutex_unlock(&p.lock)
}

@(private)
arm_progress_total :: proc(p: ^Arm_Progress, total: int) {
	if p != nil {
		sync.atomic_store(&p.total, total)
		sync.atomic_store(&p.done, 0)
	}
}

@(private)
arm_progress_step :: proc(p: ^Arm_Progress) {
	if p != nil {
		sync.atomic_add(&p.done, 1)
	}
}

@(private)
arm_cancelled :: proc(p: ^Arm_Progress) -> bool {
	return p != nil && sync.atomic_load(&p.cancelled)
}

// ---- the hands model ------------------------------------------------------------------------------

// Why arms cannot be made for a source's own graph to drive through bonemerge
// (weapon_compatible); "" when they can.
arm_weapon_problem :: proc(source: Arm_Source, target: domain.Arm_Skeleton, hands: domain.Hand_Mapping, allocator := context.allocator) -> string {
	if !source.is_model {
		return fmt.aprintf("A weapon's graph can move the arms only when the clips come from its model (.vmdl), and %s is not one.", filepath.base(source.path), allocator = allocator)
	}
	missing := make([dynamic]string, context.temp_allocator)
	for h in hands.hands {
		bones := make([dynamic]int, context.temp_allocator)
		append(&bones, h.wrist)
		for d in h.digits {
			append(&bones, ..domain.digit_bones(d))
		}
		for bone in bones {
			if name := target.bones[bone].name; domain.arm_bone_index(source.rig, name) < 0 {
				append(&missing, name)
			}
		}
	}
	if len(missing) == 0 {
		return ""
	}
	return strings.concatenate({"These target bones cannot bonemerge onto the selected weapon: ", strings.join(missing[:], ", ", context.temp_allocator), ". Use standalone export for this custom rig, or choose a weapon whose skeleton contains those bones."}, allocator)
}

@(private)
arm_export :: proc(s: Services, request: Arm_Convert_Request, target: ^Arm_Target, sources: []Arm_Source, profiles: []domain.Hand_Profile, baked: []Arm_Baked, partial: Arm_Convert_Result) -> (result: Arm_Convert_Result, failure: Arm_Failure) {
	result = partial
	if request.assets == "" || s.files.kind(request.assets) != .Directory {
		return {}, fail("invalid_request", "Choose the project's Assets folder the output goes in (--project).")
	}
	assets := request.assets
	if p := protected(s, assets, request.engine_path); p != "" {
		return {}, fail("operation_failed", p)
	}
	files: Arm_Files
	files.outputs = make([dynamic]Arm_Output)
	if target.kind == .Fbx {
		if e := arm_import_target(s, target, assets, &files); e != "" {
			return {}, fail("operation_failed", e)
		}
		result.target_model = target.asset
	}
	output_model, path_error := vmdl.normalize_asset_path(request.output_model, ".vmdl")
	if path_error != "" {
		return {}, fail("invalid_request", path_error)
	}
	if slash := strings.last_index_byte(output_model, '/'); slash >= 0 {
		output_model = strings.concatenate({asset_output_folder(s, assets, output_model[:slash], context.temp_allocator), output_model[slash:]})
	}
	result.output_model = output_model
	absolute := join({assets, output_model})
	existing_bytes, existing := s.files.read_file(absolute, context.allocator)
	if existing {
		skeleton, skeleton_error := smartport_target_skeleton(s, absolute, request.engine_path, context.temp_allocator)
		if skeleton_error != "" {
			return {}, fail("operation_failed", "The existing output model must compile before animations can be added.")
		}
		same := len(skeleton.bones) == len(target.rig.bones)
		for b in target.rig.bones {
			same &&= model.find_bone(skeleton, b.name) >= 0
		}
		if !same {
			return {}, fail("operation_failed", "The existing output model has a different skeleton. Choose the target model or a new output path.")
		}
	}
	original: string
	switch {
	case existing:
		original = string(existing_bytes)
	case target.kind == .Fbx:
		original = string(file_output(files, join({assets, target.asset})))
	case:
		target_in_project := join({assets, target.asset})
		if text, ok := s.files.read_file(target_in_project, context.allocator); ok && s.files.same(target_in_project, target.path) {
			original = string(text)
		} else {
			doc := vmdl.hand_model_document({base_model = target.asset})
			original = kv3.write_document(doc)
		}
	}
	original_doc, doc_error := kv3.parse_document(original)
	if doc_error != "" {
		return {}, fail("operation_failed", doc_error)
	}
	space, space_error := export_space_of(&original_doc)
	if space_error != "" {
		return {}, fail("operation_failed", space_error)
	}
	folder := strings.concatenate({output_model[:len(output_model) - 5], "_animations"})
	bind_path := strings.concatenate({folder, "/bind.dmx"})
	arm_put(&files, join({assets, bind_path}), write_arm_dmx(target.rig, rest_clip(target.rig), space, "bindPose"))
	// A model's helpers are its constraints' to drive; an FBX's arms have none,
	// so their bake (twist bones posed from the hand) is written.
	excluded := make([]bool, len(target.rig.bones))
	if target.kind != .Fbx {
		for h in target.mapping.hands {
			for b in h.helpers {
				excluded[b] = true
			}
		}
	}
	entries := make([dynamic]vmdl.Hand_Anim_Entry)
	named := make([]Arm_Named, len(baked), context.temp_allocator)
	for b, i in baked {
		named[i] = {sources[b.source_index].path, b.baked.name}
	}
	names := arm_clip_names(named, original)
	for &b, i in baked {
		source := sources[b.source_index]
		name := names[i]
		content := write_arm_dmx(target.rig, b.baked, space, name, excluded)
		file := strings.concatenate({folder, "/", arm_keyed_dmx(name, content, context.temp_allocator)})
		arm_put(&files, join({assets, file}), content)
		append(&entries, vmdl.Hand_Anim_Entry{name, file, b.baked.looping})
		if request.preserve_source_tracks {
			parity: i32 = !source.is_model && source.axes.front != 0 ? 2 : 1
			skeleton := arm_model_skeleton(source.rig, context.temp_allocator)
			if source.axes.up == 1 {
				skeleton.up_axis = .Y
			}
			clip := export_clip(source.rig, b.original, {factor = 1}, strings.concatenate({name, "_source_tracks"}, context.temp_allocator), context.temp_allocator)
			tracks := dmx.write_animation(skeleton, clip, clip.name, .Text, options = {forward_parity = parity})
			arm_put(&files, join({assets, folder, "source_tracks", arm_keyed_dmx(name, tracks, context.temp_allocator)}), tracks)
		}
		result.clips[i].sequence = name
	}
	graph2 := target.graph == .Anim_Graph_2
	for source in sources {
		graph2 ||= source.is_model && source.graph == .Anim_Graph_2
	}
	switch request.graph_system {
	case .Anim_Graph_1:
		graph2 = false
	case .Anim_Graph_2:
		graph2 = true
	case .None:
	}
	skeleton_source := ""
	if graph2 && request.auto_configure_anim_graph {
		skeleton_source = strings.concatenate({folder, "/skeleton.dmx"})
		arm_put(&files, join({assets, skeleton_source}), write_arm_dmx(target.rig, rest_clip(target.rig), space, "bindPose", model_skeleton = true))
	}
	setup, setup_error := vmdl.prepare_hand_vmdl(original, entries[:], {
		model_path = output_model,
		bind_source = bind_path,
		auto_graph = request.auto_configure_anim_graph,
		weapon_compatible = request.weapon_compatible,
		graph2_skeleton = skeleton_source,
	})
	if setup_error != "" {
		return {}, fail("operation_failed", setup_error)
	}
	for c, i in setup.animations {
		result.clips[i].sequence = c.sequence
	}
	vmdl_text := setup.changed ? kv3.write_document(setup.doc) : original
	if setup.graph2 {
		// Every clip shares one skeleton beside it, with a .anim per clip.
		skel_meta := arm_meta(&files, assets, setup.graph2_skel)
		scale, _ := vmdl.model_scale_and_turn(&setup.doc)
		arm_put_text(&files, join({assets, setup.graph2_skel}), vmdl.write_skeleton_document(skeleton_source, f32(scale)))
		clip_resources := make(map[string]vmdl.Graph_Resource)
		skel_folder := setup.graph2_skel[:strings.last_index_byte(setup.graph2_skel, '/') + 1]
		for sequence, dmx_source in setup.graph2_clips {
			anim := strings.concatenate({skel_folder, filepath.stem(filepath.base(dmx_source)), ".anim"})
			arm_put_text(&files, join({assets, anim}), vmdl.write_clip_document({source = dmx_source, skeleton = setup.graph2_skel, scale = 1}))
			clip_resources[sequence] = {arm_meta(&files, assets, anim), anim}
		}
		if setup.graph_path != "" {
			model_id := arm_meta(&files, assets, output_model)
			text, e := vmdl.write_graph2_from_graph1(setup.graph1, {model_id, output_model}, {skel_meta, setup.graph2_skel}, clip_resources)
			if e != "" {
				return {}, fail("operation_failed", e)
			}
			arm_put_text(&files, join({assets, setup.graph_path}), text)
		}
	} else if setup.graph_path != "" {
		arm_put_text(&files, join({assets, setup.graph_path}), setup.graph1)
	}
	changes := make([dynamic]string)
	append(&changes, ..setup.changes)
	bundles := make([dynamic]Arm_Bundle)
	if request.auto_configure_anim_graph {
		made, bundle_error := arm_weapon_bundles(s, request, target, sources, profiles, baked, output_model, graph2, assets, &files)
		if bundle_error != "" {
			return {}, fail("operation_failed", bundle_error)
		}
		append(&bundles, ..made)
		for b in made {
			if b.kind == .Copied_Graph {
				append(&changes, fmt.aprintf("Copied the weapon's graph %s with the retargeted arms baked into its owner: %s", b.graph, b.prefab))
			} else {
				append(&changes, fmt.aprintf("Created weapon graph (%s) and synchronized hands/weapon prefab: %s", strings.join(b.actions, ", ", context.temp_allocator), b.prefab))
			}
		}
	}
	// The model last: its dependencies first.
	arm_put_text(&files, absolute, vmdl_text)
	backup, commit_error := arm_commit(s, files.outputs[:], absolute, existing, request.backup)
	if commit_error != "" {
		return {}, fail("operation_failed", commit_error)
	}
	if check := arm_check_written(s, files.outputs[:], baked, target, space, assets, entries[:]); check != "" {
		return {}, fail("operation_failed", check)
	}
	result.backup = backup
	result.changes = changes[:]
	result.bundles = bundles[:]
	written := make([]string, len(files.outputs))
	for o, i in files.outputs {
		written[i] = o.path
	}
	result.files = written
	return result, {}
}

@(private)
file_output :: proc(f: Arm_Files, path: string) -> []byte {
	for o in f.outputs {
		if o.path == path {
			return o.data
		}
	}
	return nil
}

// A resource's GUID: its .meta's when it has one, else a stable new one whose
// .meta is written.
@(private)
arm_meta :: proc(f: ^Arm_Files, assets, asset: string) -> string {
	meta := join({assets, strings.concatenate({asset, ".meta"}, context.temp_allocator)})
	if existing := file_output(f^, meta); existing != nil {
		text := string(existing)
		if i := strings.index(text, "\"guid\": \""); i >= 0 && len(text) >= i + 9 + 36 {
			return strings.clone(text[i + 9:i + 9 + 36])
		}
	}
	id := vmdl.node_id(asset, "meta", context.allocator)
	arm_put_text(f, meta, vmdl.write_resource_meta(id, context.temp_allocator))
	return id
}

// Writes every output, the model last, backing the model up first; on a
// failure every file is put back as it was.
@(private)
arm_commit :: proc(s: Services, outputs: []Arm_Output, model_file: string, existing, backup: bool) -> (backup_file: string, error: string) {
	Previous :: struct {
		path:   string,
		data:   []byte,
		exists: bool,
	}
	previous := make([dynamic]Previous, context.temp_allocator)
	if existing && backup {
		backup_file = backup_path(s, model_file, backup_stamp())
		if !s.files.copy_file(model_file, backup_file) {
			return "", fmt.aprintf("cannot write the backup %s", backup_file)
		}
	}
	for o in outputs {
		data, had := s.files.read_file(o.path, context.temp_allocator)
		append(&previous, Previous{o.path, data, had})
		if !write_bytes(s, o.path, o.data) {
			for p in previous {
				if p.exists {
					write_bytes(s, p.path, p.data)
				} else {
					s.files.remove_tree(p.path)
				}
			}
			return "", fmt.aprintf("cannot write %s; the export was rolled back", o.path)
		}
	}
	return backup_file, ""
}

// Reads the written clips back and compares their mapped bones with the bake
// at the first, middle and last frame (0.1 cm, 0.02 rad), as the library
// validates the compiled model.
@(private)
arm_check_written :: proc(s: Services, outputs: []Arm_Output, baked: []Arm_Baked, target: ^Arm_Target, space: Export_Space, assets: string, entries: []vmdl.Hand_Anim_Entry) -> string {
	checked := make([dynamic]int, context.temp_allocator)
	for h in target.mapping.hands {
		for b in ([4]int{h.clavicle, h.upper_arm, h.forearm, h.wrist}) {
			if b >= 0 {
				append(&checked, b)
			}
		}
		for d in h.digits {
			append(&checked, ..domain.digit_bones(d))
		}
	}
	n := len(target.rig.bones)
	for b, i in baked {
		data, ok := s.files.read_file(join({assets, entries[i].source}, context.temp_allocator), context.temp_allocator)
		if !ok {
			return fmt.aprintf("cannot read back %s", entries[i].source)
		}
		clip, skeleton, e := dmx.read_clip(data, 0, context.temp_allocator)
		if e != "" {
			return fmt.aprintf("%s: %s", entries[i].source, e)
		}
		if clip.frames != b.baked.frames {
			return fmt.aprintf("%s has %d frames, the bake %d", entries[i].source, clip.frames, b.baked.frames)
		}
		for f in ([3]int{0, b.baked.frames / 2, b.baked.frames - 1}) {
			for bone in checked {
				k := model.find_bone(skeleton, target.rig.bones[bone].name)
				if k < 0 {
					return fmt.aprintf("%s lacks %s", entries[i].source, target.rig.bones[bone].name)
				}
				want := export_local(space, b.baked.locals[f * n + bone], target.rig.bones[bone].parent < 0)
				got := domain.Arm_XForm{clip.translations[f * clip.bone_count + k], clip.rotations[f * clip.bone_count + k]}
				if domain.arm_distance(want.pos, got.pos) > 0.1 * space.factor || domain.arm_angle_between_q(want.rot, got.rot) > 0.02 {
					return fmt.aprintf("Written sequence '%s' differs from the bake at '%s', frame %d. The export was not kept.", b.baked.name, target.rig.bones[bone].name, f)
				}
			}
		}
	}
	return ""
}

// ---- an FBX target imported into the project -------------------------------------------------------

// Writes custom hands into the project as a model: the mesh and skeleton as a
// model DMX in s&box's axes and centimetres, its materials and textures, its
// own takes, and the fit (scale onto FPS proportions, a half turn) in its
// scale modifier, under models/hand_retargeter/targets/<name>_<key>_rig9.
@(private)
arm_import_target :: proc(s: Services, target: ^Arm_Target, assets: string, files: ^Arm_Files) -> (error: string) {
	reading := target.reading
	data, ok := s.files.read_file(target.path, context.temp_allocator)
	if !ok {
		return fmt.aprintf("cannot read %s", target.path)
	}
	// Lower case: s&box looks resource paths up lower-cased, which misses a
	// folder named PSX_FPS_Unarmed_… on a case-sensitive disk (Linux).
	stem := strings.to_lower(arm_safe_name(filepath.stem(filepath.base(target.path)), context.temp_allocator), context.temp_allocator)
	folder := strings.concatenate({"models/hand_retargeter/targets/", stem, "_", arm_content_key(data, context.temp_allocator), "_rig9"})
	model_asset := strings.concatenate({folder, "/hands.vmdl"})
	to_cm := units_to_cm(reading.skeleton)
	y_up := reading.skeleton.up_axis == .Y
	skeleton := domain.engine_space(reading.skeleton, context.temp_allocator)
	scales := parent_scales(reading.skeleton)
	bones := make([]model.Bone, len(skeleton.bones), context.temp_allocator)
	for b, i in skeleton.bones {
		bones[i] = b
		bones[i].name = vmdl.compiled_node_name(b.name, context.temp_allocator)
		bones[i].rest.translation *= scales[i] * to_cm
		bones[i].rest.scale = {1, 1, 1}
	}
	skeleton.bones = bones
	skeleton.unit_meters = 0.01
	meshes := make([]model.Mesh, len(reading.meshes), context.temp_allocator)
	for m, i in reading.meshes {
		out := m
		out.positions = make([][3]f32, len(m.positions), context.temp_allocator)
		for p, k in m.positions {
			out.positions[k] = (y_up ? model.rotate(ENGINE_TURN, p) : p) * to_cm
		}
		if len(m.normals) > 0 {
			out.normals = make([][3]f32, len(m.normals), context.temp_allocator)
			for nrm, k in m.normals {
				out.normals[k] = y_up ? model.rotate(ENGINE_TURN, nrm) : nrm
			}
		}
		out.bind_positions = nil
		meshes[i] = out
	}
	absolute_folder := join({assets, folder}, context.temp_allocator)
	planned := plan_materials(s, reading, absolute_folder, folder)
	mesh_file := strings.concatenate({folder, "/hands.dmx"})
	// In the arm DMX files' axes (forward parity 1), as its bind pose, its
	// takes and the owner skeletons the hands bonemerge to.
	arm_put(files, join({assets, mesh_file}), dmx.write_model(skeleton, meshes, planned.names, "hands", forward_parity = 1, unassigned = planned.unassigned))
	if e := write_materials(s, reading, planned); e != "" {
		return e
	}
	// The takes the file holds, kept as its sequences.
	rig := arm_rig_of(skeleton, 1, context.temp_allocator)
	bind := strings.concatenate({folder, "/mesh_bind.dmx"})
	arm_put(files, join({assets, bind}), write_arm_dmx(rig, rest_clip(rig, context.temp_allocator), {factor = 1}, "bindPose"))
	entries := make([dynamic]vmdl.Hand_Anim_Entry, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	append(&names, "bindPose")
	// The takes are in the file's bone frames: read on its own skeleton, then
	// turned as the rig is.
	takes := reading
	if len(target.turns) > 0 {
		takes.skeleton = target.file_skeleton
	}
	for c, i in reading.clips {
		clip, clip_error := retarget_load_clip(s, takes, i, context.temp_allocator)
		if clip_error != "" {
			continue
		}
		n := len(rig.bones)
		arm := domain.Arm_Clip{name = c.name, fps = clip.fps, frames = clip.frames, locals = make([]domain.Arm_XForm, clip.frames * n, context.temp_allocator)}
		for f in 0 ..< clip.frames {
			for b, k in reading.skeleton.bones {
				x := domain.Arm_XForm{clip.translations[f * n + k] * scales[k] * to_cm, domain.arm_normalize_q(clip.rotations[f * n + k])}
				if b.parent < 0 && y_up {
					x = {domain.arm_rotate(ENGINE_TURN, x.pos), domain.arm_normalize_q(ENGINE_TURN * x.rot)}
				}
				arm.locals[f * n + k] = x
			}
			if len(target.ik_hands) > 0 {
				// A hand moved under its forearm: its take is under the IK
				// control the file hangs it from.
				frame := arm.locals[f * n:(f + 1) * n]
				world := make([]domain.Arm_XForm, n, context.temp_allocator)
				domain.arm_to_world(rig, frame, world)
				for moved in target.ik_hands {
					hand, file_parent := moved[0], moved[1]
					x := frame[hand]
					if file_parent >= 0 {
						x = domain.arm_compose(world[file_parent], x)
					} else if y_up {
						x = {domain.arm_rotate(ENGINE_TURN, x.pos), domain.arm_normalize_q(ENGINE_TURN * x.rot)}
					}
					frame[hand] = domain.arm_to_local(world[rig.bones[hand].parent], x)
				}
			}
			if len(target.turns) > 0 {
				domain.arm_turn_locals(rig, target.turns, arm.locals[f * n:(f + 1) * n])
			}
		}
		name, _ := domain.unique_name(strings.trim(arm_safe_name(c.name, context.temp_allocator), "-"), names[:], context.temp_allocator)
		append(&names, name)
		path := fmt.aprintf("%s/embedded_%d.dmx", folder, i)
		arm_put(files, join({assets, path}), write_arm_dmx(rig, arm, {factor = 1}, name))
		append(&entries, vmdl.Hand_Anim_Entry{name, path, false})
	}
	remaps := make([]vmdl.Material_Remap, len(planned.remaps), context.temp_allocator)
	copy(remaps, planned.remaps)
	doc := vmdl.hand_model_document({mesh = mesh_file, remaps = remaps, scale = f64(target.fit.scale) / 2.54, mirror = target.fit.turn_around})
	setup, setup_error := vmdl.prepare_hand_vmdl(kv3.write_document(doc), entries[:], {model_path = model_asset, bind_source = bind})
	if setup_error != "" {
		return setup_error
	}
	arm_put_text(files, join({assets, model_asset}), kv3.write_document(setup.doc))
	target.asset = model_asset
	// The fitted rig keeps the bone names the compiler gives them.
	fitted := make([]domain.Arm_Bone, len(target.rig.bones))
	for b, i in target.rig.bones {
		fitted[i] = b
		fitted[i].name = vmdl.compiled_node_name(b.name)
	}
	target.rig = domain.arm_skeleton_from(fitted)
	return ""
}

// ---- the weapons ---------------------------------------------------------------------------------

@(private)
Weapon_Job :: struct {
	s:        Services,
	request:  Arm_Convert_Request,
	target:   ^Arm_Target,
	source:   ^Arm_Source,
	profile:  ^domain.Hand_Profile,
	options:  domain.Hand_Motion_Options,
	combined: domain.Combined_Rig,
	folder:   string,
	assets:   string,
	files:    ^Arm_Files,
}

// The weapons among the sources: weapon models, and files holding a weapon's
// mesh beside the arms (an FPS pack's gun on its own arms). Those with a graph
// get it copied onto an owner of baked clips; those without get a generated
// action graph when the grip was kept.
@(private)
arm_weapon_bundles :: proc(s: Services, request: Arm_Convert_Request, target: ^Arm_Target, sources: []Arm_Source, profiles: []domain.Hand_Profile, baked: []Arm_Baked, output_model: string, graph2: bool, assets: string, files: ^Arm_Files) -> (bundles: []Arm_Bundle, error: string) {
	out := make([dynamic]Arm_Bundle)
	for &source, k in sources {
		if source.reading.path == "" || (!source.is_model && len(arm_weapon_meshes(&source)) == 0) {
			continue
		}
		first := -1
		for b, i in baked {
			if b.source_index == k {
				first = i
				break
			}
		}
		if first < 0 {
			continue
		}
		options := baked[first].options
		offset, has_offset := options.weapon_space_offset.?
		if source.graph == .None && !has_offset {
			continue
		}
		combined, combine_error := domain.combine_rigs(source.rig, source.mapping, target.rig, target.mapping, offset, source.graph != .None)
		if combine_error != "" {
			return nil, combine_error
		}
		job := Weapon_Job{s, request, target, &source, &profiles[k], options, combined, "", assets, files}
		bundle: Arm_Bundle
		if source.graph != .None {
			bundle, error = arm_copied_graph_bundle(&job, output_model)
		} else {
			bundle, error = arm_generated_bundle(&job, baked, k, output_model, graph2)
		}
		if error != "" {
			return nil, error
		}
		if bundle.prefab == "" {
			// No clip plays an action: no graph to generate.
			continue
		}
		eye := domain.source_eye({source.rig, source.mapping, source.axes, source.is_model})
		bundle.view_origin = eye / 2.54
		hands_groups, owner_groups: u64
		if target.kind == .Model {
			hands_groups = arm_default_body_groups(s, target.path, content_roots(s, target.path, request.engine_path))
		}
		if source.is_model {
			owner_groups = arm_default_body_groups(s, source.path, source.reading.roots)
		}
		arm_put_text(files, join({assets, bundle.prefab}), arm_prefab(bundle, target.asset, owner_groups, hands_groups))
		append(&out, bundle)
	}
	return out[:], ""
}

// The body groups a model's renderer shows by default (each group's first
// choice), 0 for none: a prefab's renderer without its mask shows every
// choice at once (the MP5's rail mount and both magazines, the arms' shadow
// blocker and debug meshes). A model without its source (a Steam install's
// stock arms) says them compiled.
@(private)
arm_default_body_groups :: proc(s: Services, path: string, roots: []string) -> u64 {
	text, ok := s.files.read_file(path, context.temp_allocator)
	if !ok {
		m, found, model_error := arm_compiled_model(s, path, context.temp_allocator)
		data := m.data
		if !found || model_error != "" || len(kv3.items_of(&data, "m_meshGroups")) == 0 {
			return 0
		}
		return m.default_groups
	}
	content := Content{s, roots}
	doc, error := vmdl.read(string(text), {load_prefab, &content}, context.temp_allocator)
	return error == "" ? doc.body_groups : 0
}

// A take of a weapon's source file on the weapon's rig, in centimetres and
// engine space at its own rate, every frame.
@(private)
weapon_take :: proc(job: ^Weapon_Job, file: string, take: int) -> (clip: domain.Arm_Clip, error: string) {
	reading := job.source.reading
	infos := []Clip_Info{{name = filepath.stem(file)}}
	sources := []Clip_Source{{file = file, take = take, start = -1, end = -1, scale = vmdl_scale(job.source)}}
	reading.clips = infos
	reading.clip_sources = sources
	tmp := job.source^
	tmp.reading = reading
	arm_infos := []Arm_Clip_Info{{name = filepath.stem(file), index = 0, compiled = -1}}
	tmp.clips = arm_infos
	return arm_load_clip(job.s, tmp, 0, 0, context.temp_allocator)
}

@(private)
vmdl_scale :: proc(source: ^Arm_Source) -> f32 {
	for c in source.reading.clip_sources {
		if c.file != "" {
			return c.scale
		}
	}
	return 1
}

// The meshes of a file source skinned to a bone that is not an arm's: the
// weapon's, held beside the arms.
@(private)
arm_weapon_meshes :: proc(source: ^Arm_Source) -> []int {
	owned := domain.arm_owned_bones(source.rig, source.mapping)
	out := make([dynamic]int, context.temp_allocator)
	meshes: for m, i in source.reading.meshes {
		for joints, v in m.joints {
			for j, k in joints {
				if m.weights[v][k] > 0 && int(j) < len(owned) && !owned[j] {
					append(&out, i)
					continue meshes
				}
			}
		}
	}
	return out[:]
}

// A file source's reading with only its weapon's meshes (none for a file
// without a weapon): what the preview draws as the weapon.
arm_weapon_reading :: proc(source: ^Arm_Source, allocator := context.allocator) -> Retarget_Source {
	out := source.reading
	picked := arm_weapon_meshes(source)
	out.meshes = make([]domain.Mesh, len(picked), allocator)
	for index, i in picked {
		out.meshes[i] = source.reading.meshes[index]
	}
	return out
}

// A source's weapon meshes as the bake's contact pass takes them: in its
// rig's rest (each vertex carried from the file's bind by its strongest
// bone, the file's units scaled to the rig's), triangles as they are; empty
// for a source without a weapon.
arm_weapon_shape :: proc(source: ^Arm_Source, allocator := context.allocator) -> (shape: domain.Weapon_Shape) {
	picked := arm_weapon_meshes(source)
	bones := source.reading.skeleton.bones
	if len(picked) == 0 || len(bones) == 0 {
		return
	}
	world := make([]matrix[4, 4]f32, len(bones), context.temp_allocator)
	inverse := make([]matrix[4, 4]f32, len(bones), context.temp_allocator)
	// What each bone's frame is stretched by (an armature exported at 100
	// holds its bones in metres under it): an offset in a bone's frame is
	// this short of the file's units.
	stretch := make([][3]f32, len(bones), context.temp_allocator)
	to_rig := make([]int, len(bones), context.temp_allocator)
	for b, i in bones {
		w := linalg.matrix4_from_trs_f32(b.rest.translation, b.rest.rotation, b.rest.scale)
		world[i] = b.parent >= 0 ? world[b.parent] * w : w
		inverse[i] = linalg.matrix4_inverse_f32(world[i])
		stretch[i] = {linalg.length(world[i][0].xyz), linalg.length(world[i][1].xyz), linalg.length(world[i][2].xyz)}
		to_rig[i] = domain.arm_bone_index(source.rig, b.name)
	}
	// The file's units onto the rig's, from the bones' lengths in both.
	along, across: f32
	for b, i in bones {
		if b.parent < 0 || to_rig[i] < 0 || to_rig[b.parent] < 0 {
			continue
		}
		along += domain.arm_distance(source.rig.rest_world[to_rig[i]].pos, source.rig.rest_world[to_rig[b.parent]].pos)
		across += linalg.length(world[i][3].xyz - world[b.parent][3].xyz)
	}
	scale: f32 = across > 1e-6 ? along / across : 1
	rest := make([dynamic][3]f32, allocator)
	carried := make([dynamic]int, allocator)
	triangles := make([dynamic][3]u32, allocator)
	for index in picked {
		m := source.reading.meshes[index]
		base := u32(len(rest))
		for p, v in m.positions {
			strongest := -1
			weight: f32 = 0
			for k in 0 ..< 4 {
				j := int(m.joints[v][k])
				if m.weights[v][k] > weight && j < len(bones) && to_rig[j] >= 0 {
					strongest, weight = j, m.weights[v][k]
				}
			}
			if strongest < 0 {
				// Its bones are not the rig's: the whole mesh is unusable.
				return {}
			}
			r := source.rig.rest_world[to_rig[strongest]]
			local := (inverse[strongest] * [4]f32{p.x, p.y, p.z, 1}).xyz * stretch[strongest] * scale
			append(&rest, r.pos + domain.arm_rotate(r.rot, local))
			append(&carried, to_rig[strongest])
		}
		for i := 0; i + 2 < len(m.indices); i += 3 {
			a, b, c := m.indices[i], m.indices[i + 1], m.indices[i + 2]
			if int(max(a, b, c)) < len(m.positions) {
				append(&triangles, [3]u32{base + a, base + b, base + c})
			}
		}
	}
	return {rest[:], carried[:], triangles[:]}
}

// A file source's weapon as the owner's model: its weapon meshes as a model
// DMX on the owner's skeleton (each vertex carried from the file's bind onto
// the owner's rest by its strongest bone), the materials those meshes use,
// and a model of them in centimetres.
@(private)
arm_weapon_owner :: proc(job: ^Weapon_Job, space: Export_Space) -> (owner: kv3.Document, error: string) {
	source := job.source
	reading: Retarget_Source
	if reading, error = retarget_open(job.s, source.path, context.temp_allocator, job.request.engine_path); error != "" {
		return
	}
	// The bones as the rig has them (scales folded into translations), so
	// a vertex's offset from its bone stays in the file's units.
	bones := reading.skeleton.bones
	scales := parent_scales(reading.skeleton)
	world := make([]matrix[4, 4]f32, len(bones), context.temp_allocator)
	inverse := make([]matrix[4, 4]f32, len(bones), context.temp_allocator)
	for b, i in bones {
		w := linalg.matrix4_from_trs_f32(b.rest.translation * scales[i], b.rest.rotation, 1)
		world[i] = b.parent >= 0 ? world[b.parent] * w : w
		inverse[i] = linalg.matrix4_inverse_f32(world[i])
	}
	// Every source bone is in the owner's skeleton, itself or as the target
	// bone of its name.
	to_owner := make([]int, len(bones), context.temp_allocator)
	for from, i in job.combined.from_source {
		if from >= 0 {
			to_owner[from] = i
		}
	}
	rest := job.combined.skeleton.rest_world
	material_index := make([]int, len(reading.materials), context.temp_allocator)
	slice.fill(material_index, -1)
	materials := make([dynamic]domain.Material, context.temp_allocator)
	reports := make([dynamic]Material_Report, context.temp_allocator)
	picked := arm_weapon_meshes(source)
	meshes := make([]model.Mesh, len(picked), context.temp_allocator)
	for index, i in picked {
		m := reading.meshes[index]
		out := m
		out.positions = make([][3]f32, len(m.positions), context.temp_allocator)
		out.normals = make([][3]f32, len(m.normals), context.temp_allocator)
		out.joints = make([][4]u16, len(m.joints), context.temp_allocator)
		out.bind_positions = nil
		for p, v in m.positions {
			strongest := 0
			for k in 1 ..< 4 {
				if m.weights[v][k] > m.weights[v][strongest] {
					strongest = k
				}
			}
			bone := int(m.joints[v][strongest])
			r := rest[to_owner[bone]]
			local := (inverse[bone] * [4]f32{p.x, p.y, p.z, 1}).xyz * source.to_cm
			out.positions[v] = (r.pos + domain.arm_rotate(r.rot, local)) * space.factor
			if v < len(m.normals) {
				n := m.normals[v]
				out.normals[v] = domain.arm_rotate(r.rot, linalg.normalize0((inverse[bone] * [4]f32{n.x, n.y, n.z, 0}).xyz))
			}
			for k in 0 ..< 4 {
				out.joints[v][k] = u16(to_owner[m.joints[v][k]])
			}
		}
		out.parts = make([]model.Mesh_Part, len(m.parts), context.temp_allocator)
		for part, k in m.parts {
			out.parts[k] = part
			if part.material < 0 || part.material >= len(reading.materials) {
				continue
			}
			if material_index[part.material] < 0 {
				material_index[part.material] = len(materials)
				append(&materials, reading.materials[part.material])
				append(&reports, reading.material_reports[part.material])
			}
			out.parts[k].material = material_index[part.material]
		}
		meshes[i] = out
	}
	reading.meshes = meshes
	reading.materials = materials[:]
	reading.material_reports = reports[:]
	planned := plan_materials(job.s, reading, join({job.assets, job.folder}, context.temp_allocator), job.folder)
	mesh_file := strings.concatenate({job.folder, "/weapon_mesh.dmx"})
	skeleton := export_skeleton(job.combined.skeleton, space, context.temp_allocator)
	arm_put(job.files, join({job.assets, mesh_file}), dmx.write_model(skeleton, meshes, planned.names, "weapon", allocator = context.temp_allocator, forward_parity = 1, unassigned = planned.unassigned))
	if error = write_materials(job.s, reading, planned); error != "" {
		return
	}
	return vmdl.hand_model_document({mesh = mesh_file, remaps = planned.remaps, scale = 1 / 2.54}), ""
}

// The weapon's clip with the target's arms baked in (a fresh stream: angle
// history restarts per clip, as the live solve's does not).
@(private)
combine_take :: proc(job: ^Weapon_Job, source_clip: domain.Arm_Clip) -> (out: domain.Arm_Clip, error: string) {
	baked: domain.Arm_Clip
	weapon := arm_weapon_shape(job.source, context.temp_allocator)
	if baked, error = domain.bake_clip(job.profile, source_clip, job.options, context.temp_allocator, &weapon); error != "" {
		return
	}
	n := len(job.combined.skeleton.bones)
	ns := len(job.source.rig.bones)
	nt := len(job.target.rig.bones)
	out = {name = source_clip.name, fps = source_clip.fps, looping = source_clip.looping, frames = source_clip.frames, locals = make([]domain.Arm_XForm, source_clip.frames * n, context.temp_allocator)}
	for f in 0 ..< source_clip.frames {
		domain.combine_frame(job.combined, job.source.rig, source_clip.locals[f * ns:(f + 1) * ns], job.target.rig, baked.locals[f * nt:(f + 1) * nt], out.locals[f * n:(f + 1) * n])
	}
	domain.align_frames(out.locals, n)
	return
}

@(private)
bone_renames :: proc(job: ^Weapon_Job) -> map[string]string {
	names := make(map[string]string)
	source, target := job.source, job.target
	for th in target.mapping.hands {
		sh, found := domain.hand_of(source.mapping, th.side)
		if !found {
			continue
		}
		put :: proc(names: ^map[string]string, source, target: domain.Arm_Skeleton, s, t: int) {
			if s >= 0 && t >= 0 && source.bones[s].name != target.bones[t].name {
				names[source.bones[s].name] = target.bones[t].name
			}
		}
		put(&names, source.rig, target.rig, sh.wrist, th.wrist)
		put(&names, source.rig, target.rig, sh.clavicle, th.clavicle)
		put(&names, source.rig, target.rig, sh.upper_arm, th.upper_arm)
		put(&names, source.rig, target.rig, sh.forearm, th.forearm)
		for td in th.digits {
			for sd in sh.digits {
				if sd.role != td.role || (sd.role == .Extra && sd.extra_slot != td.extra_slot) {
					continue
				}
				sj, tj := domain.digit_joints(sd), domain.digit_joints(td)
				for k in 0 ..< min(len(sj), len(tj)) {
					put(&names, source.rig, target.rig, sj[k], tj[k])
				}
				if sd.tip >= 0 && td.tip >= 0 {
					put(&names, source.rig, target.rig, sd.tip, td.tip)
				}
			}
		}
	}
	// The weapon's grip goals become the baked grip bones.
	for side in domain.Hand_Side {
		if job.combined.grip[side] < 0 {
			continue
		}
		goal := side == .Left ? "hand_L_to_weapon_ikrule" : "hand_R_to_weapon_ikrule"
		names[goal] = domain.GRIP_BONE_NAMES[side]
	}
	return names
}

// The owner's skeleton, the weapon's and the target's bones together.
@(private)
owner_skeleton :: proc(job: ^Weapon_Job, space: Export_Space) -> string {
	path := strings.concatenate({job.folder, "/skeleton.dmx"})
	arm_put(job.files, join({job.assets, path}), write_arm_dmx(job.combined.skeleton, rest_clip(job.combined.skeleton, context.temp_allocator), space, "bindPose", model_skeleton = true))
	return path
}


// The weapon's graph copied onto an owner: the weapon model with every
// AnimFile's take baked with the arms (AnimSubtract and delta markup kept, so
// the compiler derives the retargeted deltas), the arms' bone names carried
// into its graph, IK chains and weight lists, and two-bone IK holding each
// wrist on its baked grip bone through blends.
@(private)
arm_copied_graph_bundle :: proc(job: ^Weapon_Job, output_model: string) -> (bundle: Arm_Bundle, error: string) {
	s := job.s
	source := job.source
	text, ok := s.files.read_file(source.path, context.temp_allocator)
	if !ok {
		return {}, fmt.aprintf("cannot read %s", source.path)
	}
	graph2 := source.graph == .Anim_Graph_2
	identity := arm_content_key(transmute([]byte)fmt.tprintf("live-graph-baked-v2|%s|%s|%s|%v|%v", source.asset, job.target.asset, source.graph_file, job.options, job.combined.skeleton.bones), context.temp_allocator)
	job.folder = arm_weapon_folder(output_model, source.path, identity)
	owner_path := strings.concatenate({job.folder, "/animation.vmdl"})
	doc, parse_error := kv3.parse_document(string(text))
	if parse_error != "" {
		return {}, parse_error
	}
	prefabs := Prefab_Source{s, source.reading.roots}
	missing := vmdl.inline_prefabs(&doc, prefab_reader(&prefabs))
	notes := make([dynamic]string)
	for m in missing {
		append(&notes, fmt.aprintf("prefab %s was not found and is kept as a reference", m))
	}
	space, space_error := export_space_of(&doc)
	if space_error != "" {
		return {}, space_error
	}
	names := bone_renames(job)
	vmdl.owner_rename_bones(&doc, names)
	sequences := 0
	if !graph2 {
		// Each distinct take once, every AnimFile playing it repointed.
		baked_files := make(map[string]string, 64, context.temp_allocator)
		for a in vmdl.owner_anim_files(&doc, context.temp_allocator) {
			// ModelDoc compiles nothing of a disabled node; it stays as it was.
			if a.source == "" || kv3.bool_of(a.node, "disabled") {
				continue
			}
			key := fmt.tprintf("%s|%d", strings.to_lower(a.source, context.temp_allocator), a.take)
			path, done := baked_files[key]
			if !done {
				file := resolve(s, source.reading.roots, a.source)
				if file == "" {
					return {}, fmt.aprintf("%s: cannot find %s", a.name, a.source)
				}
				clip, clip_error := weapon_take(job, file, a.take)
				if clip_error != "" {
					return {}, fmt.aprintf("%s: %s", a.name, clip_error)
				}
				combined, combine_error := combine_take(job, clip)
				if combine_error != "" {
					return {}, fmt.aprintf("%s: %s", a.name, combine_error)
				}
				name := arm_safe_name(fmt.tprintf("%s_take%d", filepath.stem(filepath.base(a.source)), a.take), context.temp_allocator)
				path = strings.concatenate({job.folder, "/takes/", name, ".dmx"})
				arm_put(job.files, join({job.assets, path}), write_arm_dmx(job.combined.skeleton, combined, space, name))
				baked_files[key] = path
				sequences += 1
			}
			vmdl.repoint_anim_file(a, path)
		}
	}
	skeleton := owner_skeleton(job, space)
	graph_path := strings.concatenate({job.folder, graph2 ? "/weapon.ag" : "/weapon.vanmgrph"})
	vmdl.owner_setup(&doc, skeleton, graph_path, graph2)
	references := make([dynamic]string, context.temp_allocator)
	if graph2 {
		// AnimGraph2 plays .anim clips, not the model's sequences.
		drop_anim_files(&doc)
		count, graph_error := copy_graph2(job, &space, owner_path, graph_path, skeleton, &references)
		if graph_error != "" {
			return {}, graph_error
		}
		sequences = count
	} else {
		if e := copy_graph1(job, &doc, owner_path, graph_path, names, &references); e != "" {
			return {}, e
		}
	}
	warnings := make([dynamic]string)
	written := make([dynamic]string, context.temp_allocator)
	for o in job.files.outputs {
		append(&written, o.path)
	}
	append(&written, join({job.assets, owner_path}, context.temp_allocator))
	for m in arm_missing_assets(s, job.assets, job.request.engine_path, references[:], written[:], context.temp_allocator) {
		append(&warnings, fmt.aprintf("The copied graph names %s, which is in neither the project nor the install's content: the editor compiles the graph to a stub without an error, and the weapon stays in bind pose until that file exists", m))
	}
	arm_put_text(job.files, join({job.assets, owner_path}), kv3.write_document(doc))
	append(&notes, "Finger curl redistribution, shoulder relocation and forearm pronation are baked per clip; under graph blends they are interpolated, not solved again.")
	append(&notes, "Digit angle unwrapping restarts per clip, where the live solve kept it across clips.")
	return {
			kind = .Copied_Graph,
			source = source.path,
			model = owner_path,
			graph = graph_path,
			graph2 = graph2,
			prefab = strings.concatenate({job.folder, "/weapon.prefab"}),
			sequences = sequences,
			notes = notes[:],
			warnings = warnings[:],
		},
		""
}

@(private)
drop_anim_files :: proc(doc: ^kv3.Document) {
	root := kv3.member(&doc.root, "rootNode")
	children := kv3.member(root, "children")
	if children == nil {
		return
	}
	for &n in children.items {
		if kv3.text_of(&n, "_class") == "AnimationList" {
			kept := make([dynamic]kv3.Node)
			for &c in kv3.items_of(&n, "children") {
				if kv3.text_of(&c, "_class") == "AnimBindPose" {
					append(&kept, c)
				}
			}
			list := kv3.make_array()
			list.items = kept
			kv3.set(&n, "children", list)
		}
	}
}

// An AnimGraph1 graph copied with the arms' bone names, its subgraphs copied
// where they change, its IK aimed at the grip bones (added where it has none).
@(private)
copy_graph1 :: proc(job: ^Weapon_Job, owner: ^kv3.Document, owner_path, graph_path: string, names: map[string]string, references: ^[dynamic]string) -> (error: string) {
	s := job.s
	text, ok := s.files.read_file(job.source.graph_file, context.temp_allocator)
	if !ok {
		return "The source AnimGraph could not load. Restore its dependencies before exporting; it will not be replaced with a simplified graph."
	}
	graph, parse_error := kv3.parse_document(string(text))
	if parse_error != "" {
		return fmt.aprintf("%s: %s", filepath.base(job.source.graph_file), parse_error)
	}
	Reader_Data :: struct {
		s:     Services,
		roots: []string,
	}
	reader_data := Reader_Data{s, job.source.reading.roots}
	copy := domain.smartport_rebase_graph(graph, names, {&reader_data, proc(data: rawptr, path: string) -> (doc: kv3.Document, ok: bool) {
			r := (^Reader_Data)(data)
			file := resolve(r.s, r.roots, path)
			if file == "" {
				return {}, false
			}
			bytes, read := r.s.files.read_file(file, context.allocator)
			if !read {
				return {}, false
			}
			parse_error: string
			doc, parse_error = kv3.parse_document(string(bytes))
			return doc, parse_error == ""
		}}, strings.concatenate({job.folder, "/subgraphs"}))
	// IK onto the grip bones: the copy's own, else added.
	aimed := false
	check :: proc(doc: ^kv3.Document, aimed: ^bool) {
		_, targets := vmdl.graph1_ik_targets(doc, context.temp_allocator)
		for t in targets {
			for side in domain.Hand_Side {
				aimed^ ||= t == domain.GRIP_BONE_NAMES[side]
			}
		}
	}
	check(&copy.graph, &aimed)
	for _, &sub in copy.subgraphs {
		check(&sub, &aimed)
	}
	if !aimed {
		chains := make([dynamic]vmdl.Owner_Ik_Chain, context.temp_allocator)
		for h in job.target.mapping.hands {
			if h.upper_arm < 0 || h.forearm < 0 || job.combined.grip[h.side] < 0 {
				continue
			}
			bones := job.target.rig.bones
			joints := make([]string, 3)
			joints[0], joints[1], joints[2] = bones[h.upper_arm].name, bones[h.forearm].name, bones[h.wrist].name
			append(&chains, vmdl.Owner_Ik_Chain{fmt.aprintf("hr_%s_arm_IK", h.side == .Left ? "left" : "right"), joints, domain.GRIP_BONE_NAMES[h.side]})
		}
		if len(chains) > 0 {
			vmdl.owner_add_ik_chains(owner, chains[:])
			if e := vmdl.append_ik_graph1(&copy.graph, chains[:]); e != "" {
				return e
			}
		}
	}
	vmdl.graph1_preview(&copy.graph, owner_path)
	graph1_asset_paths(&copy.graph.root, references)
	arm_put_text(job.files, join({job.assets, graph_path}), kv3.write_document(copy.graph))
	for path, &sub in copy.subgraphs {
		graph1_asset_paths(&sub.root, references)
		arm_put_text(job.files, join({job.assets, path}), kv3.write_document(sub))
	}
	return ""
}

// An AnimGraph2 graph copied: each clip it plays baked with the arms into a
// clip of the owner's skeleton (additive settings kept), the arms' bone names
// carried, its IK aimed at the grip bones (added where it has none), and its
// referenced graphs copied the same way.
@(private)
copy_graph2 :: proc(job: ^Weapon_Job, space: ^Export_Space, owner_path, graph_path, skeleton_dmx: string, references: ^[dynamic]string) -> (clips: int, error: string) {
	s := job.s
	skel := strings.concatenate({skeleton_dmx[:len(skeleton_dmx) - 4], ".skel"})
	skel_id := arm_meta(job.files, job.assets, skel)
	// The model's scale: its sources' units onto inches.
	arm_put_text(job.files, join({job.assets, skel}), vmdl.write_skeleton_document(skeleton_dmx, f32(1 / (2.54 * f64(space.factor)))))
	model_id := arm_meta(job.files, job.assets, owner_path)
	names := bone_renames(job)
	resources := make(map[string]vmdl.Graph_Resource)
	resources[strings.to_lower(job.source.asset)] = {model_id, owner_path}
	done := make(map[string]bool)
	pending := make([dynamic][2]string)
	append(&pending, [2]string{job.source.graph_file, graph_path})
	for len(pending) > 0 {
		item := pop(&pending)
		file, out_path := item[0], item[1]
		text, ok := s.files.read_file(file, context.temp_allocator)
		if !ok {
			return 0, fmt.aprintf("cannot read %s", file)
		}
		value, parse_error, parsed := jsondoc.parse(string(text))
		if !parsed {
			return 0, fmt.aprintf("%s: %s", filepath.base(file), parse_error)
		}
		// The clips and graphs it names.
		refs := make([dynamic]string, context.temp_allocator)
		collect_paths(value, &refs)
		for ref in refs {
			lower := strings.to_lower(ref, context.temp_allocator)
			if lower in resources || lower in done {
				continue
			}
			done[strings.clone(lower)] = true
			switch {
			case strings.has_suffix(lower, ".anim"):
				anim, e := bake_graph2_clip(job, space, ref, skel)
				if e != "" {
					return 0, e
				}
				resources[strings.clone(lower)] = {arm_meta(job.files, job.assets, anim), anim}
				clips += 1
			case strings.has_suffix(lower, ".ag"):
				sub := resolve(s, job.source.reading.roots, ref)
				if sub == "" {
					return 0, fmt.aprintf("cannot find the referenced graph %s", ref)
				}
				copy := strings.concatenate({job.folder, "/subgraphs/", filepath.base(ref)})
				resources[strings.clone(lower)] = {arm_meta(job.files, job.assets, copy), copy}
				append(&pending, [2]string{sub, copy})
			}
		}
		vmdl.rename_bones_graph2(&value, names)
		vmdl.repoint_resources_graph2(&value, resources)
		// Point Skeleton at the owner's .skel.
		if top, is_object := &value.(jsondoc.Object); is_object {
			if _, has := jsondoc.get(top^, "Skeleton"); has {
				sk := make(jsondoc.Object)
				jsondoc.set(&sk, "Id", skel_id)
				jsondoc.set(&sk, "Path", skel)
				jsondoc.set(top, "Skeleton", sk)
			}
		}
		if out_path == graph_path {
			pairs := vmdl.graph2_ik(value, context.temp_allocator)
			aimed := false
			for p in pairs {
				for side in domain.Hand_Side {
					aimed ||= p.target == domain.GRIP_BONE_NAMES[side]
				}
			}
			if !aimed {
				add := make([dynamic]vmdl.Graph2_Ik, context.temp_allocator)
				for h in job.target.mapping.hands {
					if h.upper_arm >= 0 && h.forearm >= 0 && job.combined.grip[h.side] >= 0 {
						append(&add, vmdl.Graph2_Ik{job.target.rig.bones[h.wrist].name, domain.GRIP_BONE_NAMES[h.side]})
					}
				}
				if e := vmdl.append_two_bone_ik_graph2(&value, add[:], graph_path); e != "" {
					return 0, e
				}
			}
		}
		collect_paths(value, references)
		arm_put_text(job.files, join({job.assets, out_path}), jsondoc.to_string(value))
	}
	return
}

// The asset paths an AnimGraph1 graph names (subgraphs, models, masks): its
// strings with a folder and an extension.
graph1_asset_paths :: proc(n: ^kv3.Node, out: ^[dynamic]string) {
	#partial switch n.kind {
	case .Object:
		for &f in n.members {
			graph1_asset_paths(&f.value, out)
		}
	case .Array:
		for &item in n.items {
			graph1_asset_paths(&item, out)
		}
	case .String:
		if looks_like_asset(n.text) {
			append(out, n.text)
		}
	}
}

@(private = "file")
looks_like_asset :: proc(text: string) -> bool {
	slash := max(strings.last_index_byte(text, '/'), strings.last_index_byte(text, '\\'))
	dot := strings.last_index_byte(text, '.')
	if slash <= 0 || dot < slash + 2 || len(text) - dot < 2 || len(text) - dot > 12 {
		return false
	}
	for c in text {
		if c == ' ' || c == '\t' || c == ':' {
			return false
		}
	}
	for c in text[dot + 1:] {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_') {
			return false
		}
	}
	return true
}

// The references (s&box asset paths) that resolve in neither written (the
// files the conversion writes), the project's Assets nor the install's
// content, each once, in order. A resource there compiled only (a Steam
// install's stock models and clips) is there.
arm_missing_assets :: proc(s: Services, assets, engine_path: string, references, written: []string, allocator := context.allocator) -> []string {
	roots := make([dynamic]string, context.temp_allocator)
	append(&roots, assets)
	if engine_path != "" {
		addon_roots(s, engine_path, &roots)
	}
	missing := make([dynamic]string, allocator)
	seen := make(map[string]bool, 16, context.temp_allocator)
	outer: for ref in references {
		path, _ := strings.replace_all(ref, `\`, "/", context.temp_allocator)
		key := strings.to_lower(path, context.temp_allocator)
		if key in seen {
			continue
		}
		seen[key] = true
		at := join({assets, path}, context.temp_allocator)
		for w in written {
			if strings.equal_fold(w, at) {
				continue outer
			}
		}
		if resolve(s, roots[:], path) == "" && resolve(s, roots[:], strings.concatenate({path, "_c"}, context.temp_allocator)) == "" {
			append(&missing, strings.clone(path, allocator))
		}
	}
	return missing[:]
}

@(private)
collect_paths :: proc(v: jsondoc.Value, out: ^[dynamic]string) {
	#partial switch x in v {
	case jsondoc.Array:
		for item in x {
			collect_paths(item, out)
		}
	case jsondoc.Object:
		if p, has := jsondoc.get(x, "Path"); has {
			if text, is_text := p.(string); is_text {
				append(out, text)
			}
		}
		for m in x {
			if text, is_text := m.value.(string); is_text && (m.key == "AnimationName" || m.key == "Graph") {
				append(out, text)
			}
			collect_paths(m.value, out)
		}
	}
}

// One AnimGraph2 clip baked: its source take (from its .anim, or the input
// its compiled .anim_c records) with the arms, as a DMX the owner's .skel
// compiles, and its .anim with the same additive settings (a RelativeToClip
// base baked beside it).
@(private)
bake_graph2_clip :: proc(job: ^Weapon_Job, space: ^Export_Space, ref, skel: string) -> (anim_path: string, error: string) {
	s := job.s
	clip: Clip_Settings
	if file := resolve(s, job.source.reading.roots, ref); file != "" {
		text, _ := s.files.read_file(file, context.temp_allocator)
		root, _ := kv3.parse(string(text), context.temp_allocator)
		clip = {
			source      = kv3.get_string(root, "m_sourceFilename"),
			take        = int(kv3.get_number(root, "m_nTake", 0)),
			additive    = kv3.get_string(root, "m_additiveType"),
			base_frame  = int(kv3.get_number(root, "m_nAdditiveBaseFrameIdx", 0)),
			base_source = kv3.get_string(root, "m_additiveBaseFilename"),
			base_take   = int(kv3.get_number(root, "m_nAdditiveBaseTake", 0)),
		}
	} else if compiled := resolve(s, job.source.reading.roots, strings.concatenate({ref, "_c"}, context.temp_allocator)); compiled != "" {
		data, _ := s.files.read_file(compiled, context.temp_allocator)
		clip = compiled_clip_info(job, data, filepath.stem(filepath.base(ref)))
	}
	if clip.source == "" {
		return "", fmt.aprintf("cannot find the source of %s", ref)
	}
	name := arm_safe_name(filepath.stem(filepath.base(ref)), context.temp_allocator)
	dmx_path: string
	if dmx_path, error = bake_take_dmx(job, space, ref, clip.source, clip.take, name); error != "" {
		return
	}
	additive := clip.additive == "None" ? "" : clip.additive
	base_dmx := ""
	if additive == "RelativeToClip" {
		// The delta is taken between the two baked takes, as between the sources.
		if base_dmx, error = bake_take_dmx(job, space, ref, clip.base_source, clip.base_take, strings.concatenate({name, "_base"}, context.temp_allocator)); error != "" {
			return
		}
	}
	anim_path = strings.concatenate({job.folder, "/clips/", name, ".anim"})
	arm_put_text(job.files, join({job.assets, anim_path}), vmdl.write_clip_document({source = dmx_path, skeleton = skel, scale = 1, additive = additive, base_source = base_dmx, base_frame = clip.base_frame}))
	return anim_path, ""
}

// A take of a weapon file with the arms, written as the DMX clip name.
@(private)
bake_take_dmx :: proc(job: ^Weapon_Job, space: ^Export_Space, ref, source_file: string, take: int, name: string) -> (dmx_path: string, error: string) {
	file := resolve(job.s, job.source.reading.roots, source_file)
	if file == "" {
		return "", fmt.aprintf("%s: cannot find %s", ref, source_file)
	}
	clip, clip_error := weapon_take(job, file, take)
	if clip_error != "" {
		return "", fmt.aprintf("%s: %s", ref, clip_error)
	}
	combined, combine_error := combine_take(job, clip)
	if combine_error != "" {
		return "", fmt.aprintf("%s: %s", ref, combine_error)
	}
	dmx_path = strings.concatenate({job.folder, "/clips/", name, ".dmx"})
	// In the skeleton's units: the .skel scales its clips as it scales its bones.
	arm_put(job.files, join({job.assets, dmx_path}), write_arm_dmx(job.combined.skeleton, combined, space^, name))
	return dmx_path, ""
}

// An AnimGraph2 clip's input and additive settings (a .anim's members).
@(private)
Clip_Settings :: struct {
	source:      string,
	take:        int,
	// m_additiveType, "" or "None" for a full pose.
	additive:    string,
	base_frame:  int,
	// A RelativeToClip base's input and take.
	base_source: string,
	base_take:   int,
}

// A compiled AnimGraph2 clip (.anim_c) without its .anim: the settings its
// data still shows. Its input dependencies (REDI) are plain text in the file:
// its skeleton, the skeleton's own source (a mesh), the clip's take and a
// RelativeToClip base. The data keeps only m_bIsAdditive; at a RelativeToFrame
// base frame every animated track holds the identity, which decides the base
// (checked against sbox-public's .anim sources of the sandbox weapons).
@(private)
compiled_clip_info :: proc(job: ^Weapon_Job, data: []byte, name: string) -> (info: Clip_Settings) {
	s := job.s
	roots := job.source.reading.roots
	inputs := embedded_paths(data, {".fbx", ".dmx"})
	not_takes := make([dynamic]string, context.temp_allocator)
	for skeleton in embedded_paths(data, {".skel"}) {
		if file := resolve(s, roots, skeleton); file != "" {
			text, _ := s.files.read_file(file, context.temp_allocator)
			root, _ := kv3.parse(string(text), context.temp_allocator)
			append(&not_takes, kv3.get_string(root, "m_sourceFilename"))
		} else if compiled := resolve(s, roots, strings.concatenate({skeleton, "_c"}, context.temp_allocator)); compiled != "" {
			skeleton_data, _ := s.files.read_file(compiled, context.temp_allocator)
			append(&not_takes, ..embedded_paths(skeleton_data, {".fbx", ".dmx"}))
		}
	}
	takes := make([dynamic]string, context.temp_allocator)
	outer: for input in inputs {
		for other in not_takes {
			if strings.equal_fold(input, other) {
				continue outer
			}
		}
		append(&takes, input)
	}
	if len(takes) == 0 {
		return
	}
	r, read_error := resource.read(data, context.temp_allocator)
	if read_error != "" {
		return
	}
	i := resource.block_index(r, "DATA")
	if i < 0 {
		return
	}
	doc, decode_error := resource.decode_block(r, i, context.temp_allocator)
	if decode_error != "" {
		return
	}
	// With a RelativeToClip base there are two takes: the clip's own has its
	// frame count; between takes as long, the one its name is in.
	pick := 0
	if len(takes) > 1 {
		frames := int(kv3.integer_of(&doc.root, "m_nNumFrames"))
		best := max(int)
		for t, k in takes {
			file := resolve(s, roots, t)
			if file == "" {
				continue
			}
			clip, clip_error := weapon_take(job, file, 0)
			if clip_error != "" {
				continue
			}
			d := abs(clip.frames - frames)
			if d < best || d == best && name != "" && strings.contains(strings.to_lower(filepath.base(t), context.temp_allocator), strings.to_lower(name, context.temp_allocator)) {
				best, pick = d, k
			}
		}
	}
	info.source = takes[pick]
	if !kv3.bool_of(&doc.root, "m_bIsAdditive") {
		return
	}
	frame, identity := identity_frame(&doc.root)
	switch {
	case identity || len(takes) == 1:
		info.additive, info.base_frame = "RelativeToFrame", frame
	case:
		info.additive = "RelativeToClip"
		info.base_source = takes[pick == 0 ? 1 : 0]
	}
	return
}

// The paths with these extensions written as plain text in binary data, in
// order and once each (case aside).
@(private)
embedded_paths :: proc(data: []byte, extensions: []string) -> []string {
	lower :: proc(c: byte) -> byte {
		return c >= 'A' && c <= 'Z' ? c + 32 : c
	}
	out := make([dynamic]string, context.temp_allocator)
	scan: for end in 1 ..= len(data) {
		for extension in extensions {
			if end < len(extension) {
				continue
			}
			matched := true
			for k in 0 ..< len(extension) {
				if lower(data[end - len(extension) + k]) != extension[k] {
					matched = false
					break
				}
			}
			if !matched || (end < len(data) && data[end] >= 0x20 && data[end] < 0x7f && data[end] != '"') {
				continue
			}
			start := end
			for start > 0 && data[start - 1] >= 0x20 && data[start - 1] < 0x7f && data[start - 1] != '"' {
				start -= 1
			}
			candidate := string(data[start:end])
			if !strings.contains(candidate, "/") || strings.contains(candidate, ":") {
				continue
			}
			for seen in out {
				if strings.equal_fold(seen, candidate) {
					continue scan
				}
			}
			append(&out, candidate)
			continue scan
		}
	}
	return out[:]
}

// The first frame of a compiled AnimGraph2 clip at the identity (every track
// unrotated and unmoved to within rounding), else the one nearest it. Each
// frame's tracks start at m_compressedPoseOffsets; an animated rotation is
// three u16 (the largest component's index in the first two's top bits, three
// 15-bit components in -1/sqrt2..1/sqrt2), then an animated translation three
// u16 in the track's ranges, then an animated scale one. A still frame near
// the base differs from it by a step or two, so steps are what is counted.
@(private)
identity_frame :: proc(root: ^kv3.Node) -> (frame: int, identity: bool) {
	ROTATION_STEP :: math.SQRT_TWO / 32767
	CONSTANT_STEP :: 1e-5
	values := kv3.items_of(root, "m_compressedPoseData")
	offsets := kv3.items_of(root, "m_compressedPoseOffsets")
	tracks := kv3.items_of(root, "m_trackCompressionSettings")
	best := max(f32)
	for f in 0 ..< len(offsets) {
		start := int(kv3.integer(&offsets[f]))
		// The largest distance from the identity, in quantization steps.
		steps: f32
		for &track in tracks {
			at := start + int(kv3.integer_of(&track, "m_nTrackReadOffset"))
			if kv3.bool_of(&track, "m_bIsRotationStatic") {
				// A constant rotation holds in every frame: unless it is the identity, no frame is.
				q := kv3.items_of(&track, "m_constantRotation")
				if len(q) == 4 {
					for k in 0 ..< 3 {
						steps = max(steps, abs(f32(kv3.number(&q[k]))) / ROTATION_STEP)
					}
				}
			} else {
				if at + 3 > len(values) {
					return 0, false
				}
				d0, d1, d2 := u16(kv3.integer(&values[at])), u16(kv3.integer(&values[at + 1])), u16(kv3.integer(&values[at + 2]))
				if ((d0 >> 15) << 1) | (d1 >> 15) != 3 {
					steps = max(f32)
				}
				for d in ([3]u16{d0, d1, d2}) {
					steps = max(steps, abs(f32(d & 0x7fff) - 16383.5))
				}
				at += 3
			}
			static := kv3.bool_of(&track, "m_bIsTranslationStatic")
			if !static && at + 3 > len(values) {
				return 0, false
			}
			// A constant translation is its ranges' start.
			for axis, k in ([3]string{"m_translationRangeX", "m_translationRangeY", "m_translationRangeZ"}) {
				r := kv3.member(&track, axis)
				v := f32(kv3.number_of(r, "m_flRangeStart"))
				step := f32(CONSTANT_STEP)
				if !static {
					length := f32(kv3.number_of(r, "m_flRangeLength"))
					v += f32(kv3.integer(&values[at + k])) / 65535 * length
					step = max(length / 65535, CONSTANT_STEP)
				}
				steps = max(steps, abs(v) / step)
			}
		}
		// Within rounding (half a step each way, and a step of slack). The
		// first such frame is the base; later ones hold the same pose.
		if steps <= 1.5 {
			return f, true
		}
		if steps < best {
			best, frame = steps, f
		}
	}
	return frame, false
}

// A generated owner for a weapon without a graph (HandWeaponExport.Prepare):
// one clip per action (Idle required; a Fire made from a recoil take when
// the weapon has only additive fire), weapon tracks and arms together, the
// weapon's meshes, and an action graph in the chosen system.
@(private)
arm_generated_bundle :: proc(job: ^Weapon_Job, baked: []Arm_Baked, source_index: int, output_model: string, graph2: bool) -> (bundle: Arm_Bundle, error: string) {
	s := job.s
	source := job.source
	Picked :: struct {
		clip:  int,
		baked: int,
	}
	actions: [domain.Weapon_Action]Picked
	has: [domain.Weapon_Action]bool
	for b, i in baked {
		if b.source_index != source_index {
			continue
		}
		action, ok := domain.classify_weapon_clip(b.original.name)
		if !ok {
			continue
		}
		name := b.original.name
		if has[action] {
			current := baked[actions[action].baked].original.name
			if len(name) > len(current) || (len(name) == len(current) && name >= current) {
				continue
			}
		}
		actions[action], has[action] = {b.clip_index, i}, true
	}
	any := false
	for a in domain.Weapon_Action {
		any ||= has[a]
	}
	if !any {
		return {}, ""
	}
	extra := make([dynamic]Arm_Baked, context.temp_allocator)
	bake_named :: proc(job: ^Weapon_Job, index: int, extra: ^[dynamic]Arm_Baked) -> (int, string) {
		b, e := arm_bake(job.s, job.source^, index, job.target^, job.profile, job.request.motion, job.request.fps, context.temp_allocator)
		if e != "" {
			return -1, e
		}
		append(extra, b)
		return -2 - (len(extra) - 1), ""
	}
	pick_clip :: proc(source: ^Arm_Source, want: proc(name: string) -> bool) -> int {
		best := -1
		for c, i in source.clips {
			if !want(c.name) {
				continue
			}
			if best < 0 || len(c.name) < len(source.clips[best].name) || (len(c.name) == len(source.clips[best].name) && c.name < source.clips[best].name) {
				best = i
			}
		}
		return best
	}
	if !has[.Idle] {
		idle := pick_clip(source, proc(name: string) -> bool {a, ok := domain.classify_weapon_clip(name); return ok && a == .Idle})
		if idle < 0 {
			return {}, fmt.aprintf("'%s' has no idle clip. Add an idle animation or turn off Auto Configure AnimGraph.", source.path)
		}
		k, e := bake_named(job, idle, &extra)
		if e != "" {
			return {}, e
		}
		actions[.Idle], has[.Idle] = {idle, k}, true
	}
	if !has[.Fire] {
		// Recoil authored as an additive layer: its full take is the firing pose.
		fire := pick_clip(source, proc(name: string) -> bool {
			lower := strings.to_lower(name, context.temp_allocator)
			return strings.has_prefix(lower, "fire_") && strings.has_suffix(lower, "_delta") && !strings.contains(lower, "hold") && !strings.contains(lower, "dry")
		})
		if fire >= 0 {
			k, e := bake_named(job, fire, &extra)
			if e != "" {
				return {}, e
			}
			actions[.Fire], has[.Fire] = {fire, k}, true
		}
	}
	get :: proc(baked: []Arm_Baked, extra: []Arm_Baked, k: int) -> Arm_Baked {
		return k >= 0 ? baked[k] : extra[-2 - k]
	}
	// One rig for every action clip, the arms named as the target's.
	n := len(job.combined.skeleton.bones)
	ns := len(source.rig.bones)
	nt := len(job.target.rig.bones)
	// The owner renders the weapon: a weapon model's mesh, material, body
	// group and scale lists, so it compiles in the weapon's units; a file's
	// weapon meshes are written onto the owner's skeleton in centimetres.
	owner: kv3.Document
	space := Export_Space{factor = 1}
	if source.is_model {
		weapon_text, _ := s.files.read_file(source.path, context.temp_allocator)
		weapon_doc, weapon_error := kv3.parse_document(string(weapon_text))
		if weapon_error != "" {
			return {}, weapon_error
		}
		owner = kv3.Document{vmdl.MODELDOC30_HEADER, kv3.make_object()}
		owner_root := kv3.make_object()
		kv3.set(&owner_root, "_class", kv3.make_string("RootNode"))
		owner_children := kv3.make_array()
		if weapon_children := kv3.member(kv3.member(&weapon_doc.root, "rootNode"), "children"); weapon_children != nil {
			for &n in weapon_children.items {
				switch kv3.text_of(&n, "_class") {
				case "RenderMeshList", "MaterialGroupList", "BodyGroupList", "AttachmentList", "LODGroupList", "ModelModifierList":
					append(&owner_children.items, kv3.clone(n))
				}
			}
		}
		kv3.set(&owner_root, "children", owner_children)
		kv3.set(&owner_root, "model_archetype", kv3.make_string(""))
		kv3.set(&owner_root, "primary_associated_entity", kv3.make_string(""))
		kv3.set(&owner.root, "rootNode", owner_root)
		space_error: string
		if space, space_error = export_space_of(&owner); space_error != "" {
			return {}, space_error
		}
	}
	graph_clips := make([dynamic]vmdl.Weapon_Graph_Clip, context.temp_allocator)
	contents := make([dynamic]string, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	clip_data := make([dynamic][]byte, context.temp_allocator)
	for a in domain.Weapon_Action {
		if !has[a] {
			continue
		}
		b := get(baked, extra[:], actions[a].baked)
		combined := domain.Arm_Clip{fps = b.baked.fps, frames = b.baked.frames, looping = a == .Idle, locals = make([]domain.Arm_XForm, b.baked.frames * n, context.temp_allocator)}
		for f in 0 ..< b.baked.frames {
			domain.combine_frame(job.combined, source.rig, b.original.locals[f * ns:(f + 1) * ns], job.target.rig, b.baked.locals[f * nt:(f + 1) * nt], combined.locals[f * n:(f + 1) * n])
		}
		name := strings.concatenate({"hr_", strings.to_lower(domain.WEAPON_ACTION_NAMES[a], context.temp_allocator)})
		data := write_arm_dmx(job.combined.skeleton, combined, space, name)
		append(&graph_clips, vmdl.Weapon_Graph_Clip{int(a), name})
		append(&names, name)
		append(&contents, string(data))
		append(&clip_data, data)
	}
	bind := write_arm_dmx(job.combined.skeleton, rest_clip(job.combined.skeleton, context.temp_allocator), space, "bindPose")
	graph_text, graph_error := vmdl.write_weapon_graph1("owner.vmdl", graph_clips[:], context.temp_allocator)
	if graph_error != "" {
		return {}, graph_error
	}
	identity := arm_content_key(transmute([]byte)strings.concatenate({string(bind), strings.join(contents[:], "\n", context.temp_allocator), graph_text, graph2 ? "animgraph2" : "", "weapon-mesh-owner"}, context.temp_allocator), context.temp_allocator)
	job.folder = arm_weapon_folder(output_model, source.path, identity)
	folder := job.folder
	model_path := strings.concatenate({folder, "/animation.vmdl"})
	graph_path := strings.concatenate({folder, graph2 ? "/weapon.ag" : "/weapon.vanmgrph"})
	arm_put(job.files, join({job.assets, folder, "bind.dmx"}), bind)
	skeleton := owner_skeleton(job, space)
	for name, i in names {
		arm_put(job.files, join({job.assets, folder, strings.concatenate({name, ".dmx"}, context.temp_allocator)}), clip_data[i])
	}
	if !source.is_model {
		mesh_error: string
		if owner, mesh_error = arm_weapon_owner(job, space); mesh_error != "" {
			return {}, mesh_error
		}
	}
	entries := make([dynamic]vmdl.Hand_Anim_Entry, context.temp_allocator)
	for c in graph_clips {
		append(&entries, vmdl.Hand_Anim_Entry{c.sequence, strings.concatenate({folder, "/", c.sequence, ".dmx"}), c.action == int(domain.Weapon_Action.Idle)})
	}
	vmdl.owner_setup(&owner, skeleton, graph_path, graph2)
	setup, setup_error := vmdl.prepare_hand_vmdl(kv3.write_document(owner), entries[:], {model_path = model_path, bind_source = strings.concatenate({folder, "/bind.dmx"})})
	if setup_error != "" {
		return {}, setup_error
	}
	arm_put_text(job.files, join({job.assets, model_path}), kv3.write_document(setup.doc))
	if graph2 {
		skel := strings.concatenate({folder, "/skeleton.skel"})
		skel_id := arm_meta(job.files, job.assets, skel)
		scale, _ := vmdl.model_scale_and_turn(&setup.doc)
		arm_put_text(job.files, join({job.assets, skel}), vmdl.write_skeleton_document(skeleton, f32(scale)))
		resources := make(map[string]vmdl.Graph_Resource)
		for c in graph_clips {
			anim := strings.concatenate({folder, "/", c.sequence, ".anim"})
			arm_put_text(job.files, join({job.assets, anim}), vmdl.write_clip_document({source = strings.concatenate({folder, "/", c.sequence, ".dmx"}), skeleton = skel, scale = 1}))
			resources[c.sequence] = {arm_meta(job.files, job.assets, anim), anim}
		}
		text, e := vmdl.write_weapon_graph1(model_path, graph_clips[:], context.temp_allocator)
		if e != "" {
			return {}, e
		}
		graph, convert_error := vmdl.write_graph2_from_graph1(text, {arm_meta(job.files, job.assets, model_path), model_path}, {skel_id, skel}, resources)
		if convert_error != "" {
			return {}, convert_error
		}
		arm_put_text(job.files, join({job.assets, graph_path}), graph)
	} else {
		text, e := vmdl.write_weapon_graph1(model_path, graph_clips[:], context.temp_allocator)
		if e != "" {
			return {}, e
		}
		arm_put_text(job.files, join({job.assets, graph_path}), text)
	}
	action_names := make([]string, len(graph_clips))
	for c, i in graph_clips {
		action_names[i] = vmdl.WEAPON_ACTIONS[c.action]
	}
	return {
			kind = .Generated_Graph,
			source = source.path,
			model = model_path,
			graph = graph_path,
			graph2 = graph2,
			prefab = strings.concatenate({folder, "/weapon.prefab"}),
			actions = action_names,
			sequences = len(graph_clips),
		},
		""
}

// ---- the prefab ----------------------------------------------------------------------------------------

// The stock viewmodel prefab (the sandbox mp5_vm.prefab's pattern): an owner
// renderer playing the graph at -view origin, and the hands bonemerged onto it,
// casting no shadow. Parent it under the first-person camera.
@(private)
arm_prefab :: proc(b: Arm_Bundle, hands_model: string, owner_groups, hands_groups: u64) -> string {
	guid :: proc(b: Arm_Bundle, suffix: string) -> string {
		return arm_guid(strings.concatenate({b.prefab, suffix}, context.temp_allocator), context.temp_allocator)
	}
	vec :: proc(v: [3]f32) -> string {
		return fmt.tprintf("%v,%v,%v", v.x, v.y, v.z)
	}
	game_object :: proc(id, name, position: string, components: jsondoc.Array, children: jsondoc.Array) -> jsondoc.Object {
		o := make(jsondoc.Object)
		jsondoc.set(&o, "__guid", id)
		jsondoc.set(&o, "__version", jsondoc.Number("2"))
		jsondoc.set(&o, "Flags", jsondoc.Number("0"))
		jsondoc.set(&o, "Name", name)
		jsondoc.set(&o, "Position", position)
		jsondoc.set(&o, "Rotation", string("0,0,0,1"))
		jsondoc.set(&o, "Scale", string("1,1,1"))
		jsondoc.set(&o, "Tags", string(""))
		jsondoc.set(&o, "Enabled", true)
		jsondoc.set(&o, "NetworkMode", jsondoc.Number("2"))
		jsondoc.set(&o, "NetworkFlags", jsondoc.Number("0"))
		jsondoc.set(&o, "NetworkOrphaned", jsondoc.Number("0"))
		jsondoc.set(&o, "NetworkTransmit", true)
		jsondoc.set(&o, "OwnerTransfer", jsondoc.Number("1"))
		jsondoc.set(&o, "Components", components)
		jsondoc.set(&o, "Children", children)
		return o
	}
	renderer :: proc(id, model: string, graph: bool, merge: jsondoc.Value, graph2: string, bone_objects: bool, groups: u64) -> jsondoc.Object {
		c := make(jsondoc.Object)
		jsondoc.set(&c, "__type", string("Sandbox.SkinnedModelRenderer"))
		jsondoc.set(&c, "__guid", id)
		jsondoc.set(&c, "__enabled", true)
		jsondoc.set(&c, "Flags", jsondoc.Number("0"))
		if groups != 0 {
			jsondoc.set(&c, "BodyGroups", jsondoc.Number(fmt.tprintf("%d", groups)))
		}
		jsondoc.set(&c, "BoneMergeTarget", merge)
		jsondoc.set(&c, "CreateAttachments", bone_objects)
		jsondoc.set(&c, "CreateBoneObjects", bone_objects)
		jsondoc.set(&c, "LodOverride", nil)
		jsondoc.set(&c, "MaterialGroup", nil)
		jsondoc.set(&c, "MaterialOverride", nil)
		jsondoc.set(&c, "Materials", nil)
		jsondoc.set(&c, "Model", model)
		jsondoc.set(&c, "Morphs", make(jsondoc.Object))
		jsondoc.set(&c, "PlaybackRate", jsondoc.Number("1"))
		options := make(jsondoc.Object)
		jsondoc.set(&options, "GameLayer", false)
		jsondoc.set(&options, "OverlayLayer", true)
		jsondoc.set(&options, "BloomLayer", false)
		jsondoc.set(&options, "AfterUILayer", false)
		jsondoc.set(&c, "RenderOptions", options)
		jsondoc.set(&c, "RenderType", string("Off"))
		sequence := make(jsondoc.Object)
		jsondoc.set(&sequence, "Name", nil)
		jsondoc.set(&sequence, "Looping", true)
		jsondoc.set(&sequence, "Blending", false)
		jsondoc.set(&c, "Sequence", sequence)
		jsondoc.set(&c, "Tint", string("1,1,1,1"))
		jsondoc.set(&c, "UseAnimGraph", graph)
		if graph2 != "" {
			animation := make(jsondoc.Object)
			jsondoc.set(&animation, "Graph", graph2)
			jsondoc.set(&c, "Animation", animation)
		}
		return c
	}
	owner_go, owner_component := guid(b, "owner object"), guid(b, "owner component")
	merge := make(jsondoc.Object)
	jsondoc.set(&merge, "_type", string("component"))
	jsondoc.set(&merge, "component_id", owner_component)
	jsondoc.set(&merge, "go", owner_go)
	jsondoc.set(&merge, "component_type", string("SkinnedModelRenderer"))
	hands_components := make(jsondoc.Array)
	append(&hands_components, renderer(guid(b, "hands component"), hands_model, false, merge, "", false, hands_groups))
	hands := game_object(guid(b, "hands object"), "Hands", "0,0,0", hands_components, make(jsondoc.Array))
	owner_components := make(jsondoc.Array)
	append(&owner_components, renderer(owner_component, b.model, true, nil, b.graph2 ? b.graph : "", true, owner_groups))
	owner_children := make(jsondoc.Array)
	append(&owner_children, hands)
	owner := game_object(owner_go, "Weapon", vec(-b.view_origin), owner_components, owner_children)
	root_children := make(jsondoc.Array)
	append(&root_children, owner)
	root := game_object(guid(b, "object"), fmt.tprintf("Retargeted %s", filepath.stem(filepath.base(b.source))), "0,0,0", make(jsondoc.Array), root_children)
	jsondoc.set(&root, "__variables", make(jsondoc.Array))
	doc := make(jsondoc.Object)
	jsondoc.set(&doc, "RootObject", root)
	jsondoc.set(&doc, "ResourceVersion", jsondoc.Number("2"))
	jsondoc.set(&doc, "ShowInMenu", false)
	jsondoc.set(&doc, "MenuPath", nil)
	jsondoc.set(&doc, "MenuIcon", nil)
	jsondoc.set(&doc, "DontBreakAsTemplate", false)
	jsondoc.set(&doc, "__references", make(jsondoc.Array))
	jsondoc.set(&doc, "__version", jsondoc.Number("2"))
	return jsondoc.to_string(doc)
}

// Reads a model's prefabs by asset path from a source's roots.
@(private)
Prefab_Source :: struct {
	s:     Services,
	roots: []string,
}

@(private)
prefab_reader :: proc(p: ^Prefab_Source) -> vmdl.Prefab_Reader {
	return {p, proc(data: rawptr, path: string) -> (text: string, ok: bool) {
			r := (^Prefab_Source)(data)
			file := resolve(r.s, r.roots, path)
			if file == "" {
				return "", false
			}
			bytes, read := r.s.files.read_file(file, context.allocator)
			return string(bytes), read
		}}
}
