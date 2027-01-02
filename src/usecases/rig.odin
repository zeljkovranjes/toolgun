// The rigger: a humanoid (FBX, OBJ, glTF, GLB, Source MDL) turned into a
// rigged, skinned character for one of the three complete s&box reference
// rigs, the library's wizard run step by step. rig_run does it all for the
// CLI; the GUI calls the steps.
package usecases

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "../domain"
import "../formats/fbx"
import "../formats/gltf"
import "../formats/model"
import "../formats/obj"
import "../formats/resource"

// A reviewed landmark position (the GUI's drag, the CLI's --point).
Rig_Point :: struct {
	role:     string,
	position: [3]f32,
}

Rig_Request :: struct {
	creature:    domain.Creature_Kind,
	facing:      domain.Creature_Facing,
	template_path, save_template: string,
	bone_edits:  []domain.Rig_Bone_Edit,
	path:        string,
	profile:     domain.Rig_Profile_Kind,
	// -1 detects a hand's fingers; 0 to 5 confirms them.
	fingers:     [domain.Rig_Side]int,
	// A reviewed symmetry plane X; nil keeps the detected one.
	centerline:  Maybe(f32),
	points:      []Rig_Point,
	attachments: []domain.Rig_Attachment,
	pose:        domain.Rig_Character_Pose,
	// Refines hands with the MediaPipe prior (downloads it on first use).
	hand_prior:  bool,
	// The library's own solvers, bit for bit (slower): for parity checks.
	exact:       bool,
	// Ignore all source bones and weights before orientation and detection.
	strip_rig:   bool,
	// Which way of a humanoid's file is up.
	up:          domain.Rig_Up,
	// Leaves out the file's own tail, hair and other extra bones.
	drop_extras: bool,
	// Solves new weights for a file that has its own.
	new_skin:    bool,
	joint_volume: bool,
	// The s&box install the reference rigs are read from.
	engine_path: string,
}

// How long each stage took, in seconds.
Rig_Timings :: struct {
	import_seconds:  f64,
	profile_seconds: f64,
	body_seconds:    f64,
	hands_seconds:   f64,
	rig_seconds:     f64,
	total_seconds:   f64,
}

Rig_Result :: struct {
	wizard:  ^domain.Rig_Wizard,
	timings: Rig_Timings,
}

// Reads a character file into canonical space, turned upright and forward,
// and indexes it for the detectors (release with rig_close_character). Off
// the library's exact path, a recognised pelvis anchors the horizontal
// origin and a dense character gets the proxy it is rigged through.
rig_open_character :: proc(s: Services, path: string, exact := false, allocator := context.allocator, strip_rig := false, creature: domain.Creature_Kind = .None, facing: domain.Creature_Facing = .Auto, up := domain.Rig_Up.Auto) -> (character: ^domain.Rig_Character, error: string) {
	context.allocator = allocator
	strip := creature == .None ? strip_rig : creature != .Existing
	services := s
	if !domain.rig_can_import(path) {
		return nil, "Choose an FBX, OBJ, glTF, GLB or Source MDL character."
	}
	data, ok := s.files.read_file(path, allocator)
	if !ok {
		return nil, strings.concatenate({"cannot read ", path})
	}
	if len(data) > domain.RIG_MAXIMUM_IMPORT_BYTES {
		return nil, "The model exceeds the 512 MB import limit."
	}
	absolute := s.files.absolute_path(path, allocator)
	name := filepath.stem(path)
	extension := strings.to_lower(filepath.ext(path), context.temp_allocator)
	c: model.Imported_Character
	switch extension {
	case ".mdl":
		c, error = mdl_character(s, absolute, data, strip)
	case ".obj":
		files := obj.Files {
			read = proc(data: rawptr, path: string) -> (bytes: []byte, ok: bool) {
				s := (^Services)(data)
				return s.files.read_file(path, context.allocator)
			},
			exists = proc(data: rawptr, path: string) -> bool {
				s := (^Services)(data)
				return s.files.kind(path) == .File
			},
			list = proc(data: rawptr, folder: string, recursive: bool) -> []string {
				s := (^Services)(data)
				out := make([dynamic]string, context.temp_allocator)
				list_folder(s^, folder, recursive, &out)
				return out[:]
			},
			data = &services,
		}
		c, error = obj.read_character(data, name, absolute, files)
	case ".gltf", ".glb":
		folder := Folder_Loader{s, filepath.dir(absolute)}
		c, error = gltf.read_character(data, name, absolute, {load_relative, &folder}, proc(data: rawptr, uri: string) -> bool {
			f := (^Folder_Loader)(data)
			return f.s.files.kind(join({f.folder, unescape(uri)}, context.temp_allocator)) == .File
		}, strip_rig = strip, bind_pose = !exact)
	case:
		c, error = fbx.read_character(data, name, absolute, strip_rig = strip)
	}
	if error != "" {
		return nil, error
	}
	character = new(domain.Rig_Character)
	character^ = c
	if e := domain.rig_character_validate(character); e != "" {
		return nil, e
	}
	if !exact || s.unit.meters > 0 {
		domain.rig_settle_unit(character, filepath.base(path), s.unit, person = creature == .None)
	}
	if creature != .None {
		domain.rig_creature_orient(character, creature, facing)
		return character, ""
	}
	presets: []domain.Preset
	if !exact && len(character.existing_bones) >= domain.PRESET_MIN_CORE {
		presets = retarget_presets(s, context.temp_allocator)
	}
	domain.rig_humanoid_normalize(character, presets, exact, up, facing)
	if !exact {
		domain.rig_proxy_prepare(character)
	}
	domain.rig_sections_register(character)
	return character, ""
}

// What can be told of a mesh before it is rigged.
Rig_Looks :: struct {
	person: bool,
	// Bones it has already.
	bones:  int,
}

// Whether a file holds a person: by its skeleton when it has a whole one, else
// by standing taller than it is long and wide.
rig_looks :: proc(s: Services, path, engine_path: string, allocator := context.allocator) -> (looks: Rig_Looks, error: string) {
	context.allocator = allocator
	if !domain.rig_can_import(path) {
		return {}, "Choose an FBX, OBJ, glTF, GLB or Source MDL character."
	}
	source: Retarget_Source
	if source, error = retarget_open(s, path, engine_path = engine_path, images = false, static_meshes = true); error != "" {
		return
	}
	if len(source.meshes) == 0 {
		return {}, fmt.aprintf("%s has no mesh to rig", filepath.base(path))
	}
	looks.bones = len(source.skeleton.bones)
	if looks.bones >= domain.PRESET_MIN_CORE {
		mapping, _ := retarget_detect(s, source.skeleton, retarget_presets(s, context.temp_allocator))
		looks.person = retarget_profile(source, mapping).kind == .Humanoid
		return
	}
	extent := domain.model_extent(source.skeleton, source.meshes)
	up := source.skeleton.up_axis == .X ? 0 : source.skeleton.up_axis == .Z ? 2 : 1
	tall, a, b := extent[up], extent[(up + 1) % 3], extent[(up + 2) % 3]
	looks.person = max(a, b) < 1.1 * tall && min(a, b) < .6 * tall
	return
}

@(private)
list_folder :: proc(s: Services, folder: string, recursive: bool, out: ^[dynamic]string) {
	entries, ok := s.files.list_directory(folder, context.temp_allocator)
	if !ok {
		return
	}
	for e in entries {
		path := join({folder, e.name}, context.temp_allocator)
		switch e.kind {
		case .File:
			append(out, path)
		case .Directory:
			if recursive {
				list_folder(s, path, true, out)
			}
		case .Missing, .Other:
		}
	}
}

// Drops what the detectors and validation cached for a character.
rig_close_character :: proc(character: ^domain.Rig_Character) {
	domain.rig_sections_release(character)
	domain.rig_validation_release(character)
	domain.rig_geometry_release(character)
	domain.rig_proxy_release(character)
	domain.rig_trunk_release(character)
	domain.rig_extras_release(character)
}

// Reads one of the three reference rigs from the s&box install: its
// compiled model's bones, its _REF.fbx stock skin, and the model's ModelDoc
// settings.
rig_load_profile :: proc(s: Services, kind: domain.Rig_Profile_Kind, engine_path: string, allocator := context.allocator) -> (profile: ^domain.Rig_Profile, error: string) {
	context.allocator = allocator
	if engine_path == "" {
		return nil, "Install the Citizen content to use this reference: no s&box install was found."
	}
	source := domain.RIG_REFERENCE_SOURCES[kind]
	roots := content_roots(s, join({engine_path, "addons", "citizen", "Assets", "models"}, context.temp_allocator), engine_path)
	model_file := resolve(s, roots, source.model)
	if model_file == "" {
		return nil, strings.concatenate({"Install the Citizen content to use this reference: ", source.model, " is missing."})
	}
	text, ok := s.files.read_file(model_file, context.temp_allocator)
	if !ok {
		return nil, strings.concatenate({"cannot read ", model_file})
	}
	content := Content{s, roots}
	settings, settings_error := domain.rig_reference_model_doc_read(string(text), load_prefab, &content)
	if settings_error != "" {
		return nil, settings_error
	}
	scale, scale_error := domain.rig_reference_model_doc_scale(settings)
	if scale_error != "" {
		return nil, scale_error
	}
	// The bones come from the compiled model, as the library reads them
	// through Model; the _REF.fbx supplies only the weights.
	compiled_file := resolve(s, roots, strings.concatenate({source.model, "_c"}, context.temp_allocator))
	if compiled_file == "" {
		return nil, strings.concatenate({"Install the Citizen content to use this reference: ", source.model, "_c is missing."})
	}
	compiled_data, compiled_ok := s.files.read_file(compiled_file, context.allocator)
	if !compiled_ok {
		return nil, strings.concatenate({"cannot read ", compiled_file})
	}
	compiled, compiled_error := resource.read_model(compiled_data)
	if compiled_error != "" {
		return nil, strings.concatenate({source.model, "_c: ", compiled_error})
	}
	skin_file := resolve(s, roots, source.skin)
	if skin_file == "" {
		return nil, strings.concatenate({"The reference skin ", source.skin, " is missing."})
	}
	data, data_ok := s.files.read_file(skin_file, context.allocator)
	if !data_ok {
		return nil, strings.concatenate({"cannot read ", skin_file})
	}
	scene, scene_error := fbx.read(data)
	if scene_error != "" {
		return nil, scene_error
	}
	skin, skin_error := fbx.read_skin_clusters(data)
	if skin_error != "" {
		return nil, skin_error
	}
	unit := scene.skeleton.unit_meters > 0 ? scene.skeleton.unit_meters * 100 : 1
	factor := unit * scale * 2.54
	profile, error = domain.rig_reference_profile(kind, compiled.bones, skin, factor, settings, scale)
	if error != "" {
		return
	}
	// Raw control points are mesh-local: Citizen's body is rotated and
	// Human Female's parts have separate origins. Measure the assembled rest pose.
	axis := scene.skeleton.up_axis
	up := axis == .Y ? 1 : axis == .Z ? 2 : 0
	lo, hi := math.INF_F32, math.NEG_INF_F32
	for mesh in scene.meshes {
		for p in mesh.positions {
			lo, hi = min(lo, p[up]), max(hi, p[up])
		}
	}
	profile.reference.height_cm = (hi - lo) * factor
	return
}

@(private)
seconds_since :: proc(start: time.Tick) -> f64 {
	return time.duration_seconds(time.tick_since(start))
}

@(private = "file")
is_hand_role :: proc(role: string, side: domain.Rig_Side) -> bool {
	return domain.rig_is_finger_role(role, side)
}

// The GUI and CLI use the same preset library for an already skinned
// character. Detection retains only the matched joint positions.
rig_load_landmarks :: proc(s: Services, w: ^domain.Rig_Wizard, character: ^domain.Rig_Character, allocator := context.allocator) -> string {
	presets: []domain.Preset
	if !w.exact && character.has_existing_skin && len(character.existing_bones) >= domain.PRESET_MIN_CORE {
		presets = retarget_presets(s, context.temp_allocator)
	}
	return domain.rig_wizard_load(w, character, allocator, presets)
}

// Runs the whole wizard: import, detection, the reviewed corrections, both
// hands, and the rig with its validation. The rig is in result.wizard.rig;
// its report says whether it may be saved, and the caller closes its
// character (rig_close_character). On an error the character is closed
// already. progress (may be nil) shows the stage and stops the run with
// domain.RIG_CANCELLED.
rig_run :: proc(s: Services, request: Rig_Request, progress: ^domain.Rig_Progress = nil, allocator := context.allocator) -> (result: Rig_Result, error: string) {
	context.allocator = allocator
	previous := domain.rig_progress_enter(progress)
	defer domain.rig_progress_leave(previous)
	start := time.tick_now()
	stage := time.tick_now()
	domain.rig_progress_stage(.Import)
	character: ^domain.Rig_Character
	if character, error = rig_open_character(s, request.path, request.exact, strip_rig = request.strip_rig, creature = request.creature, facing = request.facing, up = request.up); error != "" {
		return
	}
	defer if error != "" {
		rig_close_character(character)
	}
	result.timings.import_seconds = seconds_since(stage)
	if domain.rig_cancelled() {
		return result, domain.RIG_CANCELLED
	}
	if request.creature != .None {
		result.wizard = domain.rig_wizard_make(nil)
		result.wizard.progress = progress
		error = rig_run_creature(s, request, character, result.wizard, &result.timings)
		result.timings.total_seconds = seconds_since(start)
		return
	}
	stage = time.tick_now()
	profile: ^domain.Rig_Profile
	if profile, error = rig_load_profile(s, request.profile, request.engine_path); error != "" {
		return
	}
	result.timings.profile_seconds = seconds_since(stage)
	if domain.rig_cancelled() {
		return result, domain.RIG_CANCELLED
	}
	stage = time.tick_now()
	w := domain.rig_wizard_make(profile)
	w.progress = progress
	w.exact = request.exact
	w.drop_extras = request.drop_extras
	w.new_skin = request.new_skin
	w.joint_volume = request.joint_volume
	result.wizard = w
	prior: ^Rig_Hand_Prior
	if request.hand_prior {
		prior = rig_hand_prior_create(s, true)
		w.hand_refiner = rig_hand_prior_refiner(prior)
	}
	defer if prior != nil {
		rig_hand_prior_destroy(prior)
	}
	if error = rig_load_landmarks(s, w, character); error != "" {
		return
	}
	if w.joint_volume && !w.new_skin {
		if kept := domain.rig_extras_of(character); kept != nil && kept.skinned {
			return result, "Joint volume changes skin weights. Use --new-skin to replace the file's weights."
		}
	}
	if request.pose != .Auto {
		if error = domain.rig_wizard_reset(w, request.pose); error != "" {
			return
		}
	}
	if x, ok := request.centerline.?; ok {
		if error = domain.rig_wizard_correct_centerline(w, x); error != "" {
			return
		}
	}
	if error = domain.rig_wizard_continue(w); error != "" {
		return
	}
	for p in request.points {
		if is_hand_role(p.role, .L) || is_hand_role(p.role, .R) {
			continue
		}
		if error = domain.rig_wizard_correct(w, p.role, p.position); error != "" {
			return result, strings.concatenate({p.role, ": ", error})
		}
	}
	if error = domain.rig_wizard_set_finger_counts(w, request.fingers[.L], request.fingers[.R]); error != "" {
		return
	}
	result.timings.body_seconds = seconds_since(stage)
	stage = time.tick_now()
	for side in domain.Rig_Side {
		if error = domain.rig_wizard_continue(w); error != "" {
			return
		}
		for p in request.points {
			if !is_hand_role(p.role, side) {
				continue
			}
			if error = domain.rig_wizard_correct(w, p.role, p.position); error != "" {
				return result, strings.concatenate({p.role, ": ", error})
			}
		}
	}
	result.timings.hands_seconds = seconds_since(stage)
	stage = time.tick_now()
	if error = domain.rig_wizard_continue(w); error != "" {
		return
	}
	if w.rig, error = domain.rig_attach_parts(character, w.rig, request.attachments); error != "" {
		return
	}
	result.timings.rig_seconds = seconds_since(stage)
	result.timings.total_seconds = seconds_since(start)
	return result, ""
}
