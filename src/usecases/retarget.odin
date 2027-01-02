// The retargeter: opens rigs and clips with their textured meshes, maps their
// bones to the canonical humanoid, builds their body profiles, judges whether
// a source fits a target, and keeps presets.
package usecases

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../domain"
import "../formats/ant"
import "../formats/bvh"
import "../formats/dmx"
import "../formats/fbx"
import "../formats/gltf"
import "../formats/mmd"
import "../formats/obj"
import "../formats/model"
import "../formats/renderware"
import "../formats/texture"
import "../formats/vmdl"
import "../jsondoc"

// An animation a file holds: name, frames (0 until loaded when the file does
// not say) and fps.
Clip_Info :: domain.Clip_Info

// A rig or clip file, read for mapping and preview.
Retarget_Source :: struct {
	path:         string,
	kind:         domain.Model_Format,
	skeleton:     domain.Skeleton,
	clips:        []Clip_Info,
	// Empty when the file has no mesh, as a BVH.
	meshes:       []domain.Mesh,
	materials:    []domain.Material,
	// Decoded for the preview (at most texture.PREVIEW_SIZE across), one per
	// texture source: the textures as read, with their original bytes or paths.
	images:       []domain.Image,
	textures:     []model.Texture_Source,
	// Where each material came from and what became of its textures (the
	// files found), one per material.
	material_reports: []Material_Report,
	// Where each clip's keys are, for retarget_load_clip.
	clip_sources: []Clip_Source,
	// The folders s&box paths (models/...) resolve against, for a VMDL.
	roots:        []string,
	// The file a motion needs for its skeleton: an MMD motion's model, a
	// RenderWare animation's .dff, an ANT package's joint table; "" for none.
	companion:    string,
	// What could not be read (a prefab, a mesh file, a texture), for review.
	notes:        []string,
	// What is said where the body decides which way the file faces, not what the
	// file states; "" where they agree.
	turned:       string,
	// The skeleton posed in its first clip's first frame when its rest does not
	// stand (bones nil otherwise): what its body profile is read from.
	standing:     domain.Skeleton,
	// A VMDL's attachments, by name (foot_L): where its footsteps sound.
	attachments:  []string,
	// A VMDL's ragdoll and hitboxes (prefabs included), in its mesh files'
	// units, and its ScaleAndMirror scale (1 for other files).
	physics:      vmdl.Physics,
	model_scale:  f32,
	// A VMDL's meshes: where each came from (one per mesh, in order).
	mesh_origins: []Mesh_Origin,
	// A VRM's face poses (expressions), by mesh and morph.
	expressions:  []model.Expression,
}

// The RenderMeshFile a VMDL's mesh came from, the file it read, and the
// mesh's index among that file's meshes.
Mesh_Origin :: struct {
	render:   vmdl.Render_Mesh,
	file:     string,
	mesh:     int,
	// How the file was scaled, then turned onto the model's other files.
	scale:    f32,
	align:    model.Transform,
}

Material_Report :: domain.Material_Report
Texture_Use :: domain.Texture_Use
Texture_State :: domain.Texture_State

// Where a clip's keys are: a take, an AnimGraph2 .anim naming one, or a compiled .anim_c.
Clip_Source :: struct {
	// Absolute; "" for the source file itself.
	file:  string,
	anim:  string,
	take:  int,
	// Frames kept, -1 for the clip's own ends.
	start: int,
	end:   int,
	// Scales the clip's translations to the source's units.
	scale: f32,
	// The footstep events its AnimFile carries (an .anim's are in the .anim),
	// and the bone it extracts motion from ("" for none).
	footsteps: []vmdl.Footstep,
	extracted: string,
	additive:  bool,
	// The model says the clip loops.
	looping:   bool,
	// The model plays the frames kept from the last to the first.
	reversed:  bool,
	// The frames a second the model plays it at, over the file's own; 0 for
	// those.
	fps:       f32,
	// What the model calls a file that is not there; "" for one that is.
	missing:   string,
	// ModelDoc's note on it, which says so when Toolgun made it.
	note:      string,
	// Below the roots the clip's own local translations, as ModelDoc compiles
	// a model's AnimFiles, instead of moves from its file's rest.
	absolute:  bool,
}

// An s&box armature to retarget onto: a model in the install, opened with
// retarget_open(path).
Retarget_Target :: struct {
	name: string,
	path: string,
}

// Reads a rig or clip file: FBX, glTF/GLB, BVH, DMX, MDL, MMD, RenderWare,
// EA ANT or an s&box VMDL with the meshes, prefabs, AnimGraph2 graphs and
// textures it uses. engine_path adds the install's content (models/citizen/...)
// for a VMDL outside it. images false leaves the textures undecoded (images
// nil, material reports empty), for work that needs only the skeleton and clips.
// static_meshes also opens models without bones (props): their meshes in
// model space and an empty skeleton. motion_model is the PMX or PMD an MMD
// motion moves, in place of the one found beside it.
retarget_open :: proc(s: Services, path: string, allocator := context.allocator, engine_path := "", images := true, static_meshes := false, motion_model := "") -> (source: Retarget_Source, error: string) {
	// What a model uses is looked for in the folders above it.
	path := filepath.is_abs(path) ? path : s.files.absolute_path(path, allocator)
	return retarget_open_nested(s, path, allocator, engine_path, images, static_meshes, nil, motion_model)
}

@(private = "file")
retarget_open_nested :: proc(s: Services, path: string, allocator: runtime.Allocator, engine_path: string, images, static_meshes: bool, ancestors: []string, motion_model := "") -> (source: Retarget_Source, error: string) {
	context.allocator = allocator
	data, ok := s.files.read_file(path, allocator)
	if !ok {
		return {}, fmt.aprintf("cannot read %s", path)
	}
	source.path = path
	source.model_scale = 1
	notes := make([dynamic]string)
	scene: model.Scene
	switch format_of(path, data) {
	case ".fbx":
		source.kind = .FBX
		scene, error = fbx.read(data, allocator, static_meshes)
		source.turned = settle_front(&scene.skeleton, filepath.base(path))
	case ".glb", ".gltf", ".vrm":
		source.kind = .GLTF
		folder := Folder_Loader{s, filepath.dir(path)}
		scene, error = gltf.read(data, {load_relative, &folder}, allocator, static_meshes)
	case ".bvh":
		source.kind = .BVH
		scene, error = bvh.read(string(data))
	case ".vmdl":
		source.kind = .VMDL
		error = open_vmdl(s, &source, string(data), engine_path, images, &notes, static_meshes, ancestors)
		// Set before returning: a deferred assignment to a named result is
		// not what the caller gets.
		source.notes = notes[:]
		return
	case ".mdl":
		source.kind = .MDL
		warnings: []string
		scene, _, _, warnings, error = mdl_scene(s, s.files.absolute_path(path, context.temp_allocator), data, images)
		append(&notes, ..warnings)
	case ".dmx":
		source.kind = .DMX
		scene, error = dmx.read(data)
	case ".pmx", ".pmd", ".vmd", ".vpd":
		source.kind = .MMD
		source.companion = motion_model != "" ? motion_model : companion(s, path, data)
		scene, error = mmd.read(data, read_companion(s, source.companion))
	case ".dff", ".anm", ".an5":
		source.kind = .RenderWare
		source.companion = companion(s, path, data)
		scene, error = renderware.read(data, read_companion(s, source.companion))
	case ".cba":
		source.kind = .ANT
		source.companion = companion(s, path, data)
		scene, error = ant.read(data, read_companion(s, source.companion))
	case ".obj":
		source.kind = .OBJ
		scene, error = open_obj(s, path, data, guess_up = !static_meshes, unit = s.unit)
	case:
		return {}, fmt.aprintf("%s: not a file the retargeter reads (FBX, glTF, GLB, OBJ, BVH, VMDL, DMX, MDL, MMD, RenderWare or EA ANT)", filepath.base(path))
	}
	note_companion(&source, &notes)
	if error != "" {
		return {}, error
	}
	// A unit the file does not state (BVH), or one its format assumes and
	// files break (glTF's metres, FBX's centimetres): the body's size decides,
	// and a note says so. Other files without one (DMX) keep 0, for the
	// retargeter to match bodies by size.
	// What the user says of such a file goes before all of that.
	if !scene.skeleton.unit_stated && (s.unit.meters > 0 || len(scene.skeleton.bones) > 0 && (scene.skeleton.unit_meters > 0 || source.kind == .BVH)) {
		extent := domain.model_extent(scene.skeleton, scene.meshes)
		size := max(extent.x, extent.y, extent.z)
		unit := domain.body_unit(scene.skeleton, size, s.unit)
		if was := scene.skeleton.unit_meters; was <= 0 || unit != was {
			append(&notes, domain.unit_note(filepath.base(path), size, was, unit, s.unit))
		}
		scene.skeleton.unit_meters = unit
	} else if source.kind != .OBJ && s.unit.meters > 0 && scene.skeleton.unit_meters != s.unit.meters {
		append(&notes, domain.unit_stated_note(filepath.base(path), scene.skeleton.unit_meters))
	}
	source.skeleton = scene.skeleton
	source.clips = scene.clips
	source.meshes = scene.meshes
	source.materials = scene.materials
	source.textures = scene.textures
	source.expressions = scene.expressions
	if images {
		source.images, source.material_reports = load_textures(s, scene.textures, source.materials, nil, {filepath.dir(path)}, &notes, content_roots(s, path, engine_path), path)
	}
	source.clip_sources = make([]Clip_Source, len(scene.clips))
	for &c, i in source.clip_sources {
		c = {
			take  = i,
			start = -1,
			end   = -1,
			scale = 1,
		}
	}
	// A rest that does not stand (LaFAN1's lies along one line) gives no body
	// to profile; the file's first frame does.
	if len(source.clips) > 0 {
		guess, _ := domain.detect_mapping(source.skeleton, nil)
		if !domain.rest_stands(source.skeleton, guess) {
			if clip, clip_error := retarget_load_clip(s, source, 0, context.temp_allocator); clip_error == "" {
				source.standing = domain.posed_skeleton(source.skeleton, clip, 0)
			}
		}
	}
	source.notes = notes[:]
	return source, ""
}

// An FBX states which way its front is, and exporters get that wrong where they
// turn a model on its way out: a body with a clear front decides (body_front).
// note says that it did.
@(private = "file")
settle_front :: proc(skeleton: ^domain.Skeleton, file: string) -> (note: string) {
	front, clear := domain.body_front(skeleton^)
	usual := domain.usual_front(skeleton.up_axis)
	stated := skeleton.front == 0 ? usual : skeleton.front
	if !clear || front == stated {
		return
	}
	skeleton.front = front == usual ? 0 : front
	return fmt.aprintf("%s says its front is %s, but the body in it faces %s: that is taken for its front", file, domain.axis_name(stated, context.temp_allocator), domain.axis_name(front, context.temp_allocator))
}

// Files that stay open while clips are read from them, so that one that holds
// many is read and parsed once. clip_files_close ends it; it may not be copied
// before that.
Clip_Files :: struct {
	open:  [CLIP_FILES_OPEN]Clip_File,
	count: int,
}

@(private = "file")
CLIP_FILES_OPEN :: 4

// Beside the one being read, files stay open up to so many bytes: parsed they
// take several times that.
@(private = "file")
CLIP_FILES_MOST :: 32 << 20

@(private)
Clip_File :: struct {
	path:   string,
	format: string,
	data:   []byte,
	// What it holds is in, all of it.
	arena:  virtual.Arena,
	// When it was wanted last.
	used:   int,
	fbx:    ^fbx.Takes,
	gltf:   ^gltf.Takes,
	dmx:    dmx.Takes,
}

clip_files_close :: proc(files: ^Clip_Files) {
	for &file in files.open {
		if file.path != "" {
			virtual.arena_destroy(&file.arena)
		}
	}
	files^ = {}
}

@(private = "file")
clip_file_open :: proc(s: Services, files: ^Clip_Files, path: string) -> (file: ^Clip_File, error: string) {
	files.count += 1
	for &old in files.open {
		if old.path == path {
			old.used = files.count
			return &old, ""
		}
	}
	// The one that was wanted longest ago makes way, and all when they are large.
	file = &files.open[0]
	size := 0
	for &old in files.open {
		size += len(old.data)
		if old.used < file.used {
			file = &old
		}
	}
	for &old in files.open {
		if old.path != "" && (&old == file || size > CLIP_FILES_MOST) {
			virtual.arena_destroy(&old.arena)
			old = {}
		}
	}
	outside := context.allocator
	if virtual.arena_init_growing(&file.arena) != nil {
		return nil, "out of memory"
	}
	opened := false
	defer if !opened {
		virtual.arena_destroy(&file.arena)
		file^ = {}
	}
	context.allocator = virtual.arena_allocator(&file.arena)
	context.temp_allocator = context.allocator
	read: bool
	if file.data, read = s.files.read_file(path, context.allocator); !read {
		return nil, fmt.aprintf("cannot read %s", path, allocator = outside)
	}
	file.format = format_of(path, file.data)
	switch file.format {
	case ".fbx":
		file.fbx, error = fbx.open_takes(file.data)
	case ".glb", ".gltf", ".vrm":
		folder := Folder_Loader{s, filepath.dir(path)}
		file.gltf, error = gltf.open_takes(file.data, {load_relative, &folder})
	case ".dmx":
		file.dmx, error = dmx.open_takes(file.data)
	}
	if error != "" {
		return nil, strings.clone(error, outside)
	}
	file.path, file.used, opened = strings.clone(path), files.count, true
	return file, ""
}

// Decodes one clip of a source onto its skeleton: bones the clip does not move
// hold their rest. files is for several clips in a row.
retarget_load_clip :: proc(s: Services, source: Retarget_Source, index: int, allocator := context.allocator, files: ^Clip_Files = nil) -> (clip: domain.Clip, error: string) {
	context.allocator = allocator
	one: Clip_Files
	defer clip_files_close(&one)
	files := files == nil ? &one : files
	if index < 0 || index >= len(source.clip_sources) {
		return {}, "no such clip"
	}
	from := source.clip_sources[index]
	if from.missing != "" {
		return {}, fmt.aprintf("cannot find %s", from.missing)
	}
	if strings.equal_fold(filepath.ext(from.anim), ".anim_c") {
		return ag2_retarget_clip(s, source, index, from.anim, allocator)
	}
	if from.anim != "" {
		text, ok := s.files.read_file(from.anim, context.temp_allocator)
		if !ok {
			return {}, fmt.aprintf("cannot read %s", from.anim)
		}
		anim, _, anim_error := vmdl.read_clip(string(text), source.clips[index].name, context.temp_allocator)
		if anim_error != "" {
			return {}, anim_error
		}
		from.file = resolve(s, source.roots, anim.source)
		if from.file == "" {
			if compiled := fmt.tprintf("%s_c", from.anim); s.files.kind(compiled) == .File {
				return ag2_retarget_clip(s, source, index, compiled, allocator)
			}
			return {}, fmt.aprintf("cannot find %s", anim.source)
		}
		from.take, from.start, from.end = anim.take, anim.start, anim.end
	}
	path := from.file != "" ? from.file : source.path
	file: ^Clip_File
	if file, error = clip_file_open(s, files, path); error != "" {
		return {}, error
	}
	data := file.data
	own: model.Skeleton
	switch file.format {
	case ".fbx":
		clip, own, error = fbx.read_take(file.fbx, from.take)
		if error == "" && own.up_axis != source.skeleton.up_axis {
			turn_fbx_clip(&clip, &own, source.skeleton, file.fbx.axes)
		}
	case ".glb", ".gltf", ".vrm":
		clip, own, error = gltf.read_take(file.gltf, from.take)
	case ".bvh":
		clip, own, error = bvh.read_clip(string(data))
		if error == "" {
			match_written_bones(own, source.skeleton)
		}
	case ".dmx":
		clip, own, error = dmx.read_take(file.dmx, from.take)
		if error == "" {
			match_written_bones(own, source.skeleton)
			align_roots(&clip, &own, source.skeleton, from.scale)
		}
	case ".vmd", ".vpd":
		clip, own, error = mmd.read_clip(data, read_companion(s, source.companion))
	case ".anm", ".an5":
		clip, own, error = renderware.read_clip(data, read_companion(s, source.companion), from.take)
	case ".cba":
		clip, own, error = ant.read_clip(data, read_companion(s, source.companion), from.take)
	case:
		return {}, fmt.aprintf("%s: animations in this format are not read yet", filepath.base(path))
	}
	if error != "" {
		return {}, error
	}
	// Readers may name the clip from their scratch memory: the name is kept
	// with the clip.
	name := clip.name != "" ? clip.name : source.clips[index].name
	fitted := fit_clip(clip, own, source.skeleton, from)
	if from.reversed {
		fitted = domain.reverse_clip(fitted)
	}
	fitted.name = strings.clone(name)
	return fitted, ""
}

// Smart Port writes compiled ModelDoc identifiers into DMX, and a BVH has no
// spaces in its names, but opening the model's source mesh gives back the
// artist's original names. Reconcile before both axis estimation and fitting.
// Never steal a literal match or guess between two names that compile to the
// same identifier.
@(private)
match_written_bones :: proc(clip, mesh: model.Skeleton) {
	names := make(map[string]string, context.temp_allocator)
	for bone in mesh.bones {
		key := vmdl.compiled_node_name(bone.name, context.temp_allocator)
		_, exists := names[key]
		names[key] = exists ? "" : bone.name
	}
	for &bone in clip.bones {
		if name := names[vmdl.compiled_node_name(bone.name, context.temp_allocator)]; name != "" && name != bone.name && model.find_bone(clip, name) < 0 {
			bone.name = name
		}
	}
}

// A clip on another skeleton carried onto this one by bone name, scaled and
// trimmed. Below the roots a bone keeps this skeleton's rest offset and takes
// only how far the clip moves it from its own file's rest: a clip made on
// other proportions (the Human's face clips, authored with the Citizen's eyes)
// moves this model's eyes and jaw where they are, not where that file had them.
// An absolute source keeps the clip's own translations below the roots too.
// Where the file has the same body, its bones only kept in another way (under a
// scaled armature or without one, in another unit, with another axis up, or
// without axes of their own as in a BVH), each bone goes where the file has it.
@(private)
fit_clip :: proc(clip: model.Clip, from: model.Skeleton, onto: model.Skeleton, source: Clip_Source) -> model.Clip {
	first := source.start >= 0 ? min(source.start, max(clip.frames - 1, 0)) : 0
	last := source.end >= 0 ? min(source.end, clip.frames - 1) : clip.frames - 1
	frames := max(last - first + 1, 0)
	n := len(onto.bones)
	index := make([]int, n, context.temp_allocator)
	for b, i in onto.bones {
		index[i] = model.find_bone(from, b.name)
	}
	laid, stands := same_body(from, onto, index, source.scale)
	if !stands && len(from.bones) == n && source.scale == 1 && first == 0 && frames == clip.frames {
		same := true
		for b, i in onto.bones {
			same &&= from.bones[i].name == b.name
		}
		if same {
			return clip
		}
	}
	out := model.Clip {
		name         = clip.name,
		fps          = clip.fps,
		frames       = frames,
		bone_count   = n,
		translations = make([][3]f32, frames * n),
		rotations    = make([]quaternion128, frames * n),
		scales       = make([][3]f32, frames * n),
	}
	if stands {
		carry_body(clip, first, from, onto, index, laid, source.absolute, &out)
		return out
	}
	// A leaf bone whose rest frame is turned more than a quarter turn from
	// the clip file's is the same bone authored with other axes (the Human's
	// eyes face the other way from the Citizen's its face clips were made on):
	// the clip's rotation is carried into this frame, rotation * from^-1 *
	// onto. Bones with children keep the clip's rotation (a Z-up DMX turns
	// whole chains, which align_roots answers for).
	turn := make([]quaternion128, n, context.temp_allocator)
	turned := make([]bool, n, context.temp_allocator)
	has_child := make([]bool, n, context.temp_allocator)
	for b in onto.bones {
		if b.parent >= 0 {
			has_child[b.parent] = true
		}
	}
	for b, i in onto.bones {
		if k := index[i]; k >= 0 && !has_child[i] {
			turn[i] = linalg.quaternion_inverse(from.bones[k].rest.rotation) * b.rest.rotation
			turned[i] = abs(real(turn[i])) < math.SQRT_TWO / 2
		}
	}
	for f in 0 ..< frames {
		at := (first + f) * clip.bone_count
		for i in 0 ..< n {
			o := f * n + i
			if k := index[i]; k >= 0 {
				if onto.bones[i].parent >= 0 && !source.absolute {
					out.translations[o] = onto.bones[i].rest.translation + (clip.translations[at + k] - from.bones[k].rest.translation) * source.scale
				} else {
					out.translations[o] = clip.translations[at + k] * source.scale
				}
				out.rotations[o] = turned[i] ? clip.rotations[at + k] * turn[i] : clip.rotations[at + k]
				out.scales[o] = clip.scales[at + k]
			} else {
				rest := onto.bones[i].rest
				out.translations[o], out.rotations[o], out.scales[o] = rest.translation, rest.rotation, rest.scale
			}
		}
	}
	return out
}

// How a file's space is laid on a model's: turned, then sized.
@(private)
Body_Lay :: struct {
	turn: quaternion128,
	size: f32,
}

// How far a joint of the same body may be off at rest, as a share of how far
// the joints reach from their middle.
@(private = "file")
SAME_BODY :: f32(.005)

// Whether the bones two skeletons share rest in the same places, while the
// bones' own frames differ: then a clip's numbers for one say nothing of the
// other, only where they put its bones does. index is each of onto's bones in
// from.
@(private = "file")
same_body :: proc(from, onto: model.Skeleton, index: []int, scale: f32) -> (lay: Body_Lay, ok: bool) {
	source := make([]model.Transform, len(from.bones), context.temp_allocator)
	target := make([]model.Transform, len(onto.bones), context.temp_allocator)
	model.rest_world(from, source)
	model.rest_world(onto, target)
	differ := from.up_axis != onto.up_axis
	shared: int
	centre: [2][3]f32
	for k, i in index {
		if k < 0 {
			continue
		}
		shared += 1
		centre += {source[k].translation, target[i].translation}
		a, b := from.bones[k].rest, onto.bones[i].rest
		if onto.bones[i].parent < 0 {
			// What is above it in its file, this model does not have.
			a = source[k]
		}
		differ ||= abs(real(conj(a.rotation) * b.rotation)) < 0.99999
		for axis in 0 ..< 3 {
			differ ||= abs(a.scale[axis] - b.scale[axis]) > 1e-3 * abs(b.scale[axis])
		}
	}
	if !differ || shared < 2 {
		return
	}
	centre /= f32(shared)
	spread: [2]f32
	reach: f32
	for k, i in index {
		if k >= 0 {
			spread += {linalg.length2(source[k].translation - centre[0]), linalg.length2(target[i].translation - centre[1])}
			reach = max(reach, linalg.length(target[i].translation - centre[1]))
		}
	}
	if spread[0] <= 0 || spread[1] <= 0 {
		return
	}
	lay.size = math.sqrt(spread[1] / spread[0])
	if abs(lay.size / scale - 1) < SAME_BODY {
		lay.size = scale
	}
	// The up axes say how one turns onto the other, or else the joints do.
	stands :: proc(source, target: []model.Transform, index: []int, centre: [2][3]f32, lay: Body_Lay, limit: f32) -> bool {
		for k, i in index {
			if k >= 0 && linalg.length(lay.size * model.rotate(lay.turn, source[k].translation - centre[0]) - (target[i].translation - centre[1])) > limit {
				return false
			}
		}
		return true
	}
	lay.turn = conj(domain.y_up_turn(onto)) * domain.y_up_turn(from)
	if stands(source, target, index, centre, lay, SAME_BODY * reach) {
		return lay, true
	}
	for basis in quarter_turns() {
		lay.turn = linalg.quaternion_from_matrix3_f32(basis)
		if stands(source, target, index, centre, lay, SAME_BODY * reach) {
			return lay, true
		}
	}
	return
}

// Writes frames of a clip on a body onto the same body with other bone frames:
// each bone is turned, sized and moved from its rest as the clip has it.
@(private = "file")
carry_body :: proc(clip: model.Clip, first: int, from, onto: model.Skeleton, index: []int, lay: Body_Lay, absolute: bool, out: ^model.Clip) {
	n := len(onto.bones)
	source := make([]model.Transform, len(from.bones), context.temp_allocator)
	target := make([]model.Transform, n, context.temp_allocator)
	model.rest_world(from, source)
	model.rest_world(onto, target)
	centre: [2][3]f32
	shared: int
	for k, i in index {
		if k >= 0 {
			centre += {lay.size * model.rotate(lay.turn, source[k].translation), target[i].translation}
			shared += 1
		}
	}
	// Both keep their own origin: where the whole body rests is no part of what
	// its joints are off.
	shift := (centre[1] - centre[0]) / f32(shared)
	off := make([][3]f32, n, context.temp_allocator)
	for k, i in index {
		if k >= 0 && !absolute {
			off[i] = target[i].translation - lay.size * model.rotate(lay.turn, source[k].translation) - shift
		}
	}
	moved := make([]model.Transform, len(from.bones), context.temp_allocator)
	world := make([]model.Transform, n, context.temp_allocator)
	for f in 0 ..< out.frames {
		at := (first + f) * clip.bone_count
		for b, k in from.bones {
			local := model.Transform{clip.translations[at + k], clip.rotations[at + k], clip.scales[at + k]}
			moved[k] = b.parent < 0 ? local : model.transform_mul(moved[b.parent], local)
		}
		for b, i in onto.bones {
			local := b.rest
			if k := index[i]; k >= 0 {
				turned := lay.turn * moved[k].rotation * conj(source[k].rotation) * conj(lay.turn)
				world[i] = {
					translation = lay.size * model.rotate(lay.turn, moved[k].translation) + model.rotate(turned, off[i]),
					rotation    = linalg.normalize(turned * target[i].rotation),
					scale       = target[i].scale,
				}
				for axis in 0 ..< 3 {
					if was := source[k].scale[axis]; was != 0 {
						world[i].scale[axis] *= moved[k].scale[axis] / was
					}
				}
				local = b.parent < 0 ? world[i] : model.transform_under(world[b.parent], world[i])
				local.rotation = linalg.normalize(local.rotation)
			} else {
				world[i] = b.parent < 0 ? local : model.transform_mul(world[b.parent], local)
			}
			o := f * n + i
			out.translations[o], out.rotations[o], out.scales[o] = local.translation, local.rotation, local.scale
		}
	}
}

// ---- files beside a file ------------------------------------------------------

@(private)
Folder_Loader :: struct {
	s:      Services,
	folder: string,
}

// A file named relative to a folder, %-escapes decoded (glTF URIs).
@(private)
load_relative :: proc(data: rawptr, uri: string) -> (bytes: []byte, ok: bool) {
	f := (^Folder_Loader)(data)
	name := unescape(uri)
	return f.s.files.read_file(join({f.folder, name}), context.allocator)
}

@(private)
unescape :: proc(uri: string) -> string {
	if !strings.contains_rune(uri, '%') {
		return uri
	}
	b := strings.builder_make(0, len(uri), context.temp_allocator)
	for i := 0; i < len(uri); i += 1 {
		if uri[i] == '%' && i + 2 < len(uri) {
			hi, lo := hex_digit(uri[i + 1]), hex_digit(uri[i + 2])
			if hi >= 0 && lo >= 0 {
				strings.write_byte(&b, byte(hi << 4 | lo))
				i += 2
				continue
			}
		}
		strings.write_byte(&b, uri[i])
	}
	return strings.to_string(b)
}

@(private)
hex_digit :: proc(c: byte) -> int {
	switch c {
	case '0' ..= '9':
		return int(c - '0')
	case 'a' ..= 'f':
		return int(c - 'a' + 10)
	case 'A' ..= 'F':
		return int(c - 'A' + 10)
	}
	return -1
}

// The last part of a path written with / or \ (exporters write Windows paths).
@(private)
base_name :: proc(path: string) -> string {
	if i := strings.last_index_any(path, `/\`); i >= 0 {
		return path[i + 1:]
	}
	return path
}

// Decodes the textures materials use, looking for each where exporters leave
// them (find_texture), and gives each its alpha: from a translucency map's
// brightness, and for a material whose file does not say how its alpha draws,
// from the texture's own alpha. A texture that cannot be found or decoded
// leaves its materials untextured. reports (one per material, or nil for new
// ones) get what became of each material's textures. asset_roots are the
// content folders an s&box asset path in a texture's name resolves against.
@(private)
load_textures :: proc(s: Services, sources: []model.Texture_Source, materials: []model.Material, reports: []Material_Report, folders: []string, notes: ^[dynamic]string, asset_roots: []string, model_path := "") -> ([]model.Image, []Material_Report) {
	search := Texture_Search{folders = folders, roots = asset_roots, model_path = model_path}
	images := make([]model.Image, len(sources))
	color_uses := make([]Texture_Use, len(sources), context.temp_allocator)
	alpha_uses := make([]Texture_Use, len(sources), context.temp_allocator)
	used := make([]bool, len(sources), context.temp_allocator)
	for m in materials {
		if m.texture >= 0 && m.texture < len(sources) {
			used[m.texture] = true
		}
	}
	for source, i in sources {
		if !used[i] {
			continue
		}
		color := &color_uses[i]
		decoded := false
		switch {
		case len(source.image.pixels) > 0:
			images[i], decoded = source.image, true
			color^ = {written = source.image.name, state = .Procedural}
		case len(source.data) > 0:
			images[i], decoded = texture.decode(source.data, base_name(source.path))
			color^ = {written = source.path, state = decoded ? .Embedded : .Undecodable}
		case source.path != "":
			data, file := find_texture(s, &search, source.path, notes)
			color^ = {written = source.path, file = file, state = .Missing}
			if len(data) > 0 {
				images[i], decoded = texture.decode(data, base_name(file))
				color.state = decoded ? .Found : .Undecodable
			}
		}
		if color.state == .Missing || color.state == .Undecodable {
			append(notes, fmt.aprintf("texture %s was %s", base_name(source.path), color.state == .Missing ? "not found" : "not decoded"))
		}
		if source.alpha_path == "" {
			continue
		}
		alpha := &alpha_uses[i]
		data, file := find_texture(s, &search, source.alpha_path, notes)
		alpha^ = {written = source.alpha_path, file = file, state = .Missing}
		if len(data) == 0 {
			append(notes, fmt.aprintf("texture %s was not found", base_name(source.alpha_path)))
			continue
		}
		mask, ok := texture.decode(data, base_name(source.alpha_path), allocator = context.temp_allocator)
		if !ok {
			alpha.state = .Undecodable
			append(notes, fmt.aprintf("texture %s was not decoded", base_name(source.alpha_path)))
			continue
		}
		alpha.state = .Found
		if !decoded && source.path == "" && len(source.data) == 0 {
			// Only an alpha: white, tinted by the material.
			images[i], decoded = texture.white(mask.width, mask.height), true
		}
		if decoded {
			texture.apply_alpha(images[i], mask)
		}
	}
	reports := reports
	if reports == nil {
		reports = make([]Material_Report, len(materials))
	}
	for &m, i in materials {
		if m.texture < 0 || m.texture >= len(sources) {
			if m.alpha == .Auto {
				m.alpha = m.base_color.a < 1 ? .Blend : .Opaque
			}
			continue
		}
		reports[i].color, reports[i].alpha = color_uses[m.texture], alpha_uses[m.texture]
		if len(images[m.texture].pixels) == 0 {
			m.texture = -1
			if m.alpha == .Auto {
				m.alpha = .Opaque
			}
			continue
		}
		if m.alpha == .Auto {
			m.alpha = texture.alpha_mode(images[m.texture])
			// A cut-out or blended texture in a file that cannot say is a
			// card (hair, lashes, foliage) seen from both sides.
			m.double_sided = m.alpha != .Opaque
		}
	}
	return images, reports
}

// Retargeter retains the resolved file for export, but only needs the bytes
// until it has decoded the preview.
@(private)
find_texture :: proc(s: Services, search: ^Texture_Search, path: string, notes: ^[dynamic]string) -> ([]byte, string) {
	data, file, error := read_model_texture(s, search, slashes(unescape(path)))
	if error != "" {
		append(notes, error)
		return nil, ""
	}
	return data, strings.clone(file)
}

// One search per load or save. Cache folder listings only for this operation:
// the user can restore a missing map and save again without reimporting.
@(private)
Texture_Search :: struct {
	folders, roots: []string,
	model_path, engine_path: string,
	listings: map[string][]string,
}

@(private)
read_model_texture :: proc(s: Services, search: ^Texture_Search, path: string) -> (data: []byte, file, error: string) {
	file, error = texture_file(s, search, path)
	if file == "" {
		return
	}
	ok: bool
	if data, ok = s.files.read_file(file, context.temp_allocator); !ok {
		error = fmt.aprintf("Cannot read texture '%s'.", file)
	}
	return
}

// Prefer an authored path, then a matching filename, then an image with the
// same stem (e.g. exported PNG for a PSD). Never pick by directory order.
@(private)
texture_file :: proc(s: Services, search: ^Texture_Search, path: string) -> (file, error: string) {
	if path == "" {
		return
	}
	allocator := context.allocator
	context.allocator = context.temp_allocator
	name := base_name(path)
	stem := filepath.stem(name)
	if filepath.is_abs(path) {
		if s.files.kind(path) == .File {
			file = path
		}
	} else {
		for folder in search.folders {
			direct := join({folder, path})
			if s.files.kind(direct) == .File {
				file = direct
				break
			}
		}
	}
	if file != "" && picture_rank(name) >= 0 {
		return
	}
	// Paths from another machine can still identify a precise project asset.
	if i := strings.last_index(strings.to_lower(path), "/assets/"); i >= 0 && file == "" {
		if search.roots == nil && search.model_path != "" {
			search.roots = content_roots(s, search.model_path, search.engine_path)
		}
		for root in search.roots {
			asset := join({root, path[i + len("/assets/"):]})
			if s.files.kind(asset) == .File {
				file = asset
				break
			}
		}
		if file != "" && picture_rank(name) >= 0 {
			return
		}
	}
	// Within each folder, prefer loose images over copies in subfolders.
	// A PNG and a JPEG are alternatives, not two copies of the same file.
	Match :: struct {
		path: string,
		depth, rank: int,
		tied: bool,
	}
	alternative: Match
	fbm, parent_fbm := "", ""
	if strings.equal_fold(filepath.ext(search.model_path), ".fbx") {
		fbm = strings.concatenate({filepath.stem(search.model_path), ".fbm"})
		parent_fbm = join({"..", fbm})
	}
	for folder in search.folders {
		for sub, i in ([?]string{"", fbm, parent_fbm, "textures", "Textures", "materials", "../textures", "../Textures"}) {
			if i > 0 && sub == "" {
				continue
			}
			dir := sub == "" ? folder : join({folder, sub})
			files, listed := search.listings[dir]
			if !listed {
				found := make([dynamic]string, context.temp_allocator)
				list_files(s, dir, sub != "" && sub != "materials", &found)
				files = found[:]
				search.listings[dir] = files
			}
			exact, other: Match
			for candidate in files {
				base := filepath.base(candidate)
				best := &exact
				rank := 0
				if !strings.equal_fold(base, name) {
					if alternative.path != "" || !strings.equal_fold(filepath.stem(base), stem) {
						continue
					}
					rank = picture_rank(base)
					if rank < 0 {
						continue
					}
					best = &other
				}
				depth := strings.count(candidate, "/") + strings.count(candidate, "\\")
				if best.path == "" || depth < best.depth || depth == best.depth && rank < best.rank {
					best^ = {path = candidate, depth = depth, rank = rank}
				} else if depth == best.depth && rank == best.rank {
					best.tied = true
				}
			}
			if exact.path != "" && file == "" {
				if exact.tied {
					return "", fmt.aprintf("More than one texture matches '%s'. Restore its authored relative path.", name, allocator = allocator)
				}
				file = exact.path
				if picture_rank(name) >= 0 {
					return
				}
			}
			if other.path != "" {
				alternative = other
			}
		}
	}
	if alternative.tied {
		return "", fmt.aprintf("More than one texture matches '%s'. Restore its authored relative path.", name, allocator = allocator)
	}
	return alternative.path != "" ? alternative.path : file, ""
}

@(private)
picture_rank :: proc(name: string) -> int {
	extension := filepath.ext(name)
	for ext, i in ([?]string{".png", ".tga", ".webp", ".jpg", ".jpeg", ".bmp", ".dds"}) {
		if strings.equal_fold(extension, ext) {
			return i
		}
	}
	return -1
}

// ---- VMDL ---------------------------------------------------------------------

@(private)
Content :: struct {
	s:     Services,
	roots: []string,
}

// The folders an s&box path resolves against: the model's ancestors (the one
// holding models/ is its project's Assets) and every addon's Assets in the
// install the model lies in or that engine_path names.
@(private)
content_roots :: proc(s: Services, path, engine_path: string) -> []string {
	roots := make([dynamic]string)
	folder := filepath.dir(path)
	for _ in 0 ..< 10 {
		append(&roots, folder)
		parent := filepath.dir(folder)
		if parent == folder {
			break
		}
		folder = parent
	}
	engines := make([dynamic]string, context.temp_allocator)
	if engine_path != "" {
		append(&engines, engine_path)
	}
	if i := strings.index(forward(path), "/addons/"); i >= 0 {
		append(&engines, path[:i])
	}
	for engine in engines {
		addon_roots(s, engine, &roots)
	}
	return roots[:]
}

// Every addon's Assets folder in the install at engine.
@(private)
addon_roots :: proc(s: Services, engine: string, roots: ^[dynamic]string) {
	addons := join({engine, "addons"}, context.temp_allocator)
	entries, ok := s.files.list_directory(addons, context.temp_allocator)
	if !ok {
		return
	}
	for e in entries {
		if e.kind == .Directory {
			append(roots, join({addons, e.name, "Assets"}))
		}
	}
}

// An s&box path (models/x.fbx) as a file, trying each root and, where the
// disk's case differs from the path's, matching names without regard to case.
@(private)
resolve :: proc(s: Services, roots: []string, path: string) -> string {
	if path == "" {
		return ""
	}
	clean, _ := strings.replace_all(path, `\`, "/", context.temp_allocator)
	for root in roots {
		full := join({root, clean})
		if s.files.kind(full) == .File {
			return full
		}
	}
	for root in roots {
		if found := resolve_case(s, root, clean); found != "" {
			return found
		}
	}
	return ""
}

@(private)
resolve_case :: proc(s: Services, root, path: string) -> string {
	at := root
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		if part == "" {
			continue
		}
		exact := join({at, part}, context.temp_allocator)
		if s.files.kind(exact) != .Missing {
			at = exact
			continue
		}
		entries, ok := s.files.list_directory(at, context.temp_allocator)
		if !ok {
			return ""
		}
		next := ""
		for e in entries {
			if strings.equal_fold(e.name, part) {
				next = join({at, e.name}, context.temp_allocator)
				break
			}
		}
		if next == "" {
			return ""
		}
		at = next
	}
	return s.files.kind(at) == .File ? strings.clone(at) : ""
}

@(private)
load_prefab :: proc(data: rawptr, path: string) -> (text: string, ok: bool) {
	c := (^Content)(data)
	file := resolve(c.s, c.roots, path)
	if file == "" {
		return "", false
	}
	bytes: []byte
	bytes, ok = c.s.files.read_file(file, context.allocator)
	return string(bytes), ok
}

// The skeleton of several mesh files as one, joined by bone name: a file's new
// bones hang from their parent by name, its new roots turned by align (the
// file's frame onto the model's).
@(private)
Skeleton_Builder :: struct {
	bones: [dynamic]model.Bone,
	scale: f32,
}

@(private)
merge_bones :: proc(b: ^Skeleton_Builder, skeleton: model.Skeleton, scale: f32, align: model.Transform) -> []u16 {
	index := make([]u16, len(skeleton.bones), context.temp_allocator)
	for bone, i in skeleton.bones {
		found := -1
		for existing, k in b.bones {
			if existing.name == bone.name {
				found = k
				break
			}
		}
		if found < 0 {
			found = len(b.bones)
			added := bone
			added.rest.translation *= scale
			if bone.parent >= 0 {
				added.parent = int(index[bone.parent])
				added.rest.translation *= align.scale
			} else {
				added.parent = -1
				added.rest.translation = model.transform_point(align, added.rest.translation)
				added.rest.rotation = align.rotation * added.rest.rotation
			}
			append(&b.bones, added)
		}
		index[i] = u16(found)
	}
	return index
}

@(private)
open_vmdl :: proc(s: Services, source: ^Retarget_Source, text, engine_path: string, images: bool, notes: ^[dynamic]string, static_meshes: bool, ancestors: []string) -> (error: string) {
	source.roots = content_roots(s, source.path, engine_path)
	content := Content{s, source.roots}
	doc: vmdl.Model
	if doc, error = vmdl.read(text, {load_prefab, &content}); error != "" {
		return
	}
	for m in doc.missing {
		append(notes, fmt.aprintf("prefab %s was not found", m))
	}
	source.attachments = doc.attachments
	source.physics = doc.physics
	source.model_scale = doc.scale
	builder := Skeleton_Builder {
		bones = make([dynamic]model.Bone),
	}
	unit_meters: f32
	up_axis := model.Up_Axis.Z
	front: [3]f32
	meshes := make([dynamic]model.Mesh)
	origins := make([dynamic]Mesh_Origin)
	materials := make([dynamic]model.Material)
	textures := make([dynamic]model.Texture_Source)
	reports := make([dynamic]Material_Report)
	material_of := make(map[string]int, 16, context.temp_allocator)
	scenes := make(map[string]model.Scene, 8, context.temp_allocator)
	missing := make(map[string]bool, 8, context.temp_allocator)
	texture_folders := make([dynamic]string, context.temp_allocator)
	append(&texture_folders, filepath.dir(source.path))

	for render in doc.meshes {
		file := resolve(s, source.roots, render.filename)
		if file == "" {
			// One note per file, however many meshes name it (a prop's gibs).
			if !missing[render.filename] {
				missing[render.filename] = true
				append(notes, fmt.aprintf("mesh file %s was not found", render.filename))
			}
			continue
		}
		scene, cached := scenes[file]
		if !cached {
			extension := strings.to_lower(filepath.ext(file), context.temp_allocator)
			switch extension {
			case ".fbx", ".dmx", ".obj", ".glb", ".gltf":
			case:
				append(notes, fmt.aprintf("mesh file %s: only FBX, DMX, OBJ and glTF meshes are read", render.filename))
				continue
			}
			data, ok := s.files.read_file(file, context.allocator)
			if !ok {
				append(notes, fmt.aprintf("cannot read %s", file))
				continue
			}
			scene_error: string
			switch extension {
			case ".dmx":
				scene, scene_error = dmx.read(data)
			case ".obj":
				scene, scene_error = open_obj(s, file, data, guess_up = !static_meshes)
			case ".glb", ".gltf":
				folder := Folder_Loader{s, filepath.dir(file)}
				scene, scene_error = gltf.read(data, {load_relative, &folder}, context.allocator, static_meshes)
			case:
				scene, scene_error = fbx.read(data, context.allocator, static_meshes)
				settle_front(&scene.skeleton, filepath.base(file))
			}
			if scene_error != "" {
				append(notes, fmt.aprintf("%s: %s", render.filename, scene_error))
				continue
			}
			scenes[file] = scene
			append(&texture_folders, filepath.dir(file))
		}
		scale := doc.scale * render.scale
		if len(builder.bones) == 0 {
			up_axis, front = scene.skeleton.up_axis, scene.skeleton.front
			if scene.skeleton.unit_meters > 0 && scale > 0 {
				unit_meters = scene.skeleton.unit_meters / scale
			}
		}
		// A DMX may be authored in another frame than the FBX meshes beside it
		// (the Citizen's head is Z-up, its body Y-up): turn it onto them by the
		// bones they share.
		align := model.TRANSFORM_IDENTITY
		if len(builder.bones) > 0 && strings.has_suffix(strings.to_lower(file, context.temp_allocator), ".dmx") {
			align = frame_alignment(builder.bones[:], scene.skeleton, scale)
		}
		bone_index := merge_bones(&builder, scene.skeleton, scale, align)
		mesh_folder := filepath.dir(render.filename)
		for mesh, mesh_index in scene.meshes {
			if !keeps(render, mesh.name) {
				continue
			}
			append(&origins, Mesh_Origin{render = render, file = file, mesh = mesh_index, scale = scale, align = align})
			out := mesh
			out.positions = slice.clone(mesh.positions)
			for &p in out.positions {
				p = model.transform_point(align, p * scale)
			}
			if len(mesh.bind_positions) > 0 {
				out.bind_positions = slice.clone(mesh.bind_positions)
				for &p in out.bind_positions {
					p = model.transform_point(align, p * scale)
				}
			}
			if len(mesh.normals) > 0 {
				out.normals = slice.clone(mesh.normals)
				for &n in out.normals {
					n = model.rotate(align.rotation, n)
				}
			}
			if len(mesh.morphs) > 0 {
				out.morphs = make([]model.Morph, len(mesh.morphs))
				for morph, k in mesh.morphs {
					deltas := slice.clone(morph.deltas)
					for &d in deltas {
						d = model.rotate(align.rotation, d * scale)
					}
					normals := slice.clone(morph.normal_deltas)
					for &n in normals {
						n = model.rotate(align.rotation, n)
					}
					out.morphs[k] = {name = morph.name, deltas = deltas, normal_deltas = normals}
				}
			}
			if len(mesh.joints) > 0 {
				out.joints = slice.clone(mesh.joints)
				for &j, v in out.joints {
					for k in 0 ..< 4 {
						if mesh.weights[v][k] > 0 && int(j[k]) < len(bone_index) {
							j[k] = bone_index[j[k]]
						}
					}
				}
			}
			out.parts = slice.clone(mesh.parts)
			for &part in out.parts {
				if part.material < 0 || part.material >= len(scene.materials) {
					continue
				}
				m := scene.materials[part.material]
				index, seen := material_of[m.name]
				if !seen {
					index = len(materials)
					material_of[m.name] = index
					material, report := vmdl_material(s, source.roots, doc, mesh_folder, m, scene.textures, &textures)
					append(&materials, material)
					append(&reports, report)
				}
				part.material = index
			}
			append(&meshes, out)
		}
	}
	source.meshes = meshes[:]
	source.mesh_origins = origins[:]
	source.materials = materials[:]
	source.textures = textures[:]
	if images {
		source.images, source.material_reports = load_textures(s, textures[:], source.materials, reports[:], texture_folders[:], notes, source.roots)
	}

	// Clips: the model's own animations, then those its AnimGraph2 graphs play.
	clips := make([dynamic]Clip_Info)
	clip_sources := make([dynamic]Clip_Source)
	for a in doc.animations {
		if a.source == "" {
			continue
		}
		file := resolve(s, source.roots, a.source)
		info := Clip_Info {
			name = a.name,
			fps  = max(a.fps, 0),
		}
		if a.start >= 0 && a.end >= a.start {
			info.frames = a.end - a.start + 1
		} else {
			info.frames, info.fps = take_length(s, file, a.take, info.fps)
		}
		append(&clips, info)
		append(&clip_sources, Clip_Source{file = file, missing = file == "" ? a.source : "", note = a.note, take = a.take, start = a.start, end = a.end, scale = doc.scale, footsteps = a.footsteps, extracted = a.extract_motion.bone, additive = a.additive, looping = a.looping, reversed = a.reversed, fps = max(a.fps, 0)})
	}
	graph_skeleton := ""
	for candidate in animation_graphs(s, source, doc) {
		if candidate.error != "" {
			append(notes, fmt.aprintf("%s: %s", filepath.base(candidate.path), candidate.error))
			continue
		}
		graph := candidate.graph
		if graph_skeleton == "" {
			graph_skeleton = graph.skeleton
		}
		for clip in graph.clips {
			name := filepath.stem(base_name(clip))
			duplicate := false
			for c in clips {
				duplicate ||= strings.equal_fold(c.name, name)
			}
			if duplicate {
				continue
			}
			anim := resolve(s, source.roots, clip)
			if anim == "" {
				anim = compiled_file(&Smartport_Files{s, source.roots}, clip)
			}
			if anim == "" {
				append(notes, fmt.aprintf("Graph animation not found: %s", clip))
				continue
			}
			append(&clips, Clip_Info{name = strings.clone(name)})
			append(&clip_sources, Clip_Source{anim = anim, start = -1, end = -1, scale = doc.scale})
		}
	}
	source.clips = clips[:]
	source.clip_sources = clip_sources[:]

	// A model without meshes of its own takes its bones from its AnimGraph2
	// skeleton, its base model or its first animation.
	if len(builder.bones) == 0 {
		fallback := ""
		if graph_skeleton != "" {
			if skel_file := resolve(s, source.roots, graph_skeleton); skel_file != "" {
				if data, ok := s.files.read_file(skel_file, context.temp_allocator); ok {
					if skel, skel_error := vmdl.read_skeleton(string(data)); skel_error == "" {
						fallback = resolve(s, source.roots, skel.source)
					}
				}
			}
		}
		if fallback == "" && doc.base_model != "" {
			fallback = resolve(s, source.roots, doc.base_model)
		}
		if fallback == "" && len(clip_sources) > 0 {
			fallback = clip_sources[0].file
		}
		if fallback != "" {
			// Base models and graph sources can refer back to the current
			// document, including through an alias. Bound the path as well.
			chain: [16]string
			if len(ancestors) >= len(chain) {
				return fmt.aprintf("VMDL base chain too deep: %s", fallback)
			}
			copy(chain[:], ancestors)
			chain[len(ancestors)] = source.path
			parents := chain[:len(ancestors) + 1]
			for parent in parents {
				if fallback == parent {
					return fmt.aprintf("Circular VMDL reference: %s", fallback)
				}
			}
			base, base_error := retarget_open_nested(s, fallback, context.allocator, engine_path, images, false, parents)
			if base_error != "" {
				return base_error
			}
			is_model := base.kind == .VMDL
			merge_bones(&builder, base.skeleton, is_model ? 1 : doc.scale, model.TRANSFORM_IDENTITY)
			up_axis, front = base.skeleton.up_axis, base.skeleton.front
			if base.skeleton.unit_meters > 0 {
				unit_meters = is_model ? base.skeleton.unit_meters : base.skeleton.unit_meters / doc.scale
			}
			if len(source.meshes) == 0 && is_model {
				source.meshes, source.materials, source.images, source.material_reports = base.meshes, base.materials, base.images, base.material_reports
				source.textures = base.textures
			}
		}
	}
	if len(builder.bones) == 0 && !(static_meshes && len(source.meshes) > 0) {
		return fmt.aprintf("%s: no skeleton found in its meshes, graph or animations", filepath.base(source.path))
	}
	source.skeleton = {
		bones       = builder.bones[:],
		up_axis     = up_axis,
		front       = front,
		unit_meters = unit_meters,
	}
	return ""
}

// Whether a render mesh's import filter keeps a mesh node.
@(private)
keeps :: proc(render: vmdl.Render_Mesh, name: string) -> bool {
	listed := false
	for e in render.exceptions {
		listed ||= strings.equal_fold(e, name)
	}
	return render.exclude_by_default ? listed : !listed
}

@(private)
Model_Graph :: struct {
	path:      string,
	graph:     vmdl.Graph,
	error:     string,
	inherited: bool,
}

// Keep the parsed graph: a stock .ag is several MB and reading its owner
// already visits the whole graph.
@(private)
animation_graphs :: proc(s: Services, source: ^Retarget_Source, doc: vmdl.Model) -> []Model_Graph {
	context.allocator = context.temp_allocator
	open :: proc(s: Services, path: string) -> (result: Model_Graph) {
		if data, ok := s.files.read_file(path, context.temp_allocator); ok {
			result.path = path
			result.graph, result.error = vmdl.read_graph(string(data), context.temp_allocator)
		}
		return
	}
	graphs := make([dynamic]Model_Graph)
	if doc.animation_graph != "" {
		if file := resolve(s, source.roots, doc.animation_graph); file != "" {
			append(&graphs, open(s, file))
		}
		return graphs[:]
	}
	folder := filepath.dir(source.path)
	model_name := base_name(source.path)
	for candidate in ([?]string{folder, join({folder, "animgraphs"}, context.temp_allocator)}) {
		entries, ok := s.files.list_directory(candidate, context.temp_allocator)
		if !ok {
			continue
		}
		for e in entries {
			if e.kind != .File || !strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ".ag") {
				continue
			}
			file := open(s, join({candidate, e.name}))
			if strings.equal_fold(base_name(file.graph.model), model_name) {
				append(&graphs, file)
			}
		}
	}

	// A renamed Human copy still names its classic graph but no longer
	// sits beside the matching .ag. Only inherit that graph for the same
	// render meshes: a different model may reuse the classic graph.
	if len(graphs) > 0 || len(doc.meshes) == 0 || !strings.equal_fold(filepath.ext(doc.anim_graph), ".vanmgrph") {
		return graphs[:]
	}
	companion := strings.concatenate({doc.anim_graph[:len(doc.anim_graph) - len(".vanmgrph")], ".ag"})
	path := resolve(s, source.roots, companion)
	if path == "" {
		return nil
	}
	file := open(s, path)
	owner := resolve(s, source.roots, file.graph.model)
	if owner == "" || file.graph.skeleton == "" {
		return nil
	}
	data, ok := s.files.read_file(owner, context.temp_allocator)
	if !ok {
		return nil
	}
	original, error := vmdl.read(string(data), {load_prefab, &Content{s, source.roots}})
	if error != "" || !strings.equal_fold(original.anim_graph, doc.anim_graph) || len(original.meshes) != len(doc.meshes) {
		return nil
	}
	for mesh, i in original.meshes {
		if !strings.equal_fold(mesh.filename, doc.meshes[i].filename) {
			return nil
		}
	}
	file.inherited = true
	append(&graphs, file)
	return graphs[:]
}

// A mesh material as s&box shows it: its .vmat (through the model's default
// remaps, else beside the mesh file) with its colour texture or tint, its
// translucency map, how its alpha draws and whether both faces show; an eye
// shader's iris made from its values; the mesh file's own material when no
// .vmat is found.
@(private)
vmdl_material :: proc(s: Services, roots: []string, doc: vmdl.Model, mesh_folder: string, m: model.Material, scene_textures: []model.Texture_Source, textures: ^[dynamic]model.Texture_Source) -> (result: model.Material, report: Material_Report) {
	result = m
	result.texture = -1
	vmat_name := strings.concatenate({m.name, ".vmat"}, context.temp_allocator)
	candidates := make([dynamic]string, context.temp_allocator)
	for remap in doc.material_remaps {
		if strings.equal_fold(base_name(remap.from), vmat_name) {
			append(&candidates, remap.to)
			if !strings.contains_any(remap.to, `/\`) {
				append(&candidates, join({mesh_folder, remap.to}, context.temp_allocator))
			}
		}
	}
	append(&candidates, join({mesh_folder, vmat_name}, context.temp_allocator))
	append(&candidates, join({mesh_folder, "materials", vmat_name}, context.temp_allocator))
	append(&candidates, join({"materials", vmat_name}, context.temp_allocator))
	for candidate in candidates {
		file := resolve(s, roots, candidate)
		if file == "" {
			continue
		}
		data, ok := s.files.read_file(file, context.temp_allocator)
		if !ok {
			continue
		}
		vmat, material_error := vmdl.read_material(string(data), context.temp_allocator)
		if material_error != "" {
			continue
		}
		// s&box's own way to write it, on Windows too: it goes into models.
		asset, _ := strings.replace_all(candidate, "\\", "/", context.temp_allocator)
		report.file, report.asset, report.shader = file, strings.clone(asset), strings.clone(vmat.shader)
		result.base_color = vmat.tint
		result.double_sided = vmat.double_sided
		result.alpha, result.alpha_cutoff = .Opaque, 0.5
		switch {
		case vmat.translucent:
			result.alpha = .Blend
			result.base_color.a = vmat.opacity
		case vmat.alpha_test:
			result.alpha, result.alpha_cutoff = .Mask, vmat.alpha_reference
		}
		source: model.Texture_Source
		switch {
		case vmat.procedural_eye:
			e := vmat.eye
			source.image = texture.eye_image({iris_color = e.iris_color.rgb, iris_radius = e.iris_radius, iris_center = e.iris_center, pupil = e.pupil, seed = e.seed})
		case vmat.color_texture != "":
			// Found or not, the load reports what became of it.
			source.path = resolve(s, roots, vmat.color_texture)
			if source.path == "" {
				source.path = strings.clone(vmat.color_texture)
			}
		}
		if vmat.translucency != "" && result.alpha != .Opaque {
			source.alpha_path = resolve(s, roots, vmat.translucency)
			if source.alpha_path == "" {
				source.alpha_path = strings.clone(vmat.translucency)
			}
		}
		if source.path != "" || source.alpha_path != "" || len(source.image.pixels) > 0 {
			if source.path != "" || len(source.image.pixels) > 0 {
				// The texture carries the colour.
				result.base_color.rgb = 1
			}
			result.texture = len(textures)
			append(textures, source)
		}
		return
	}
	if m.texture >= 0 && m.texture < len(scene_textures) {
		result.texture = len(textures)
		append(textures, scene_textures[m.texture])
	}
	return
}

// ---- mapping ------------------------------------------------------------------

// Maps a skeleton's bones to the canonical humanoid: the best fitting preset,
// completed by the skeleton's structure, or structure and names alone (preset
// is then "").
retarget_detect :: proc(s: Services, skeleton: domain.Skeleton, presets: []domain.Preset) -> (mapping: domain.Bone_Mapping, preset: string) {
	return domain.detect_mapping(skeleton, presets)
}

// The mapping one preset gives, its gaps filled from the structure and
// settled as auto-detection settles its own.
retarget_apply_preset :: proc(skeleton: domain.Skeleton, preset: domain.Preset) -> domain.Bone_Mapping {
	return domain.apply_preset(skeleton, preset)
}

// The body profile, read off the source's standing pose: its rest, or its
// first clip's first frame when the rest does not stand.
retarget_profile :: proc(source: Retarget_Source, mapping: domain.Bone_Mapping, allocator := context.allocator) -> domain.Body_Profile {
	skeleton := source.standing.bones != nil ? source.standing : source.skeleton
	return domain.build_profile(skeleton, mapping, allocator)
}

retarget_compatibility :: proc(source, target: domain.Body_Profile, source_mapping, target_mapping: domain.Bone_Mapping, allocator := context.allocator) -> domain.Compatibility {
	return domain.compatibility(source, target, source_mapping, target_mapping, allocator)
}

// ---- presets ------------------------------------------------------------------

@(private)
SHIPPED_PRESETS := #load_directory("../../assets/retarget/presets")

// Where user presets are kept, in toolgun's config folder.
@(private)
user_presets_folder :: proc(s: Services, allocator := context.allocator) -> string {
	folder := s.env.config_directory(context.temp_allocator)
	if folder == "" {
		return ""
	}
	return join({folder, "retarget", "presets"}, allocator)
}

@(private)
shipped_presets :: proc(allocator := context.allocator) -> []domain.Preset {
	presets := make([dynamic]domain.Preset, 0, len(SHIPPED_PRESETS), allocator)
	for file in SHIPPED_PRESETS {
		if preset, ok := parse_preset(string(file.data), allocator); ok {
			append(&presets, preset)
		}
	}
	return presets[:]
}

// The shipped presets, then the user's (which replace a shipped one of the same name).
retarget_presets :: proc(s: Services, allocator := context.allocator) -> []domain.Preset {
	context.allocator = allocator
	presets := make([dynamic]domain.Preset, 0, len(SHIPPED_PRESETS) + 4)
	append(&presets, ..shipped_presets())
	folder := user_presets_folder(s, context.temp_allocator)
	if folder == "" {
		return presets[:]
	}
	entries, _ := s.files.list_directory(folder, context.temp_allocator)
	for e in entries {
		if e.kind != .File || !strings.has_suffix(e.name, ".json") {
			continue
		}
		data, ok := s.files.read_file(join({folder, e.name}, context.temp_allocator), context.temp_allocator)
		if !ok {
			continue
		}
		preset, parsed := parse_preset(string(data))
		if !parsed {
			continue
		}
		preset.user = true
		replaced := false
		for &p in presets {
			if p.name == preset.name {
				p = preset
				replaced = true
			}
		}
		if !replaced {
			append(&presets, preset)
		}
	}
	return presets[:]
}

// A preset file: {name, label, prefixes, rest_pose, up_axis, units, root,
// root_bone, bones: {role: [names]}, twist_bones: [{name, role}]}.
parse_preset :: proc(text: string, allocator := context.allocator) -> (preset: domain.Preset, ok: bool) {
	context.allocator = allocator
	value, _, parsed := jsondoc.parse(text, context.temp_allocator)
	object, is_object := value.(jsondoc.Object)
	if !parsed || !is_object {
		return {}, false
	}
	text_of :: proc(o: jsondoc.Object, key: string) -> string {
		v, _ := jsondoc.get(o, key)
		s, _ := v.(string)
		return strings.clone(s)
	}
	preset.name = text_of(object, "name")
	if preset.name == "" {
		return {}, false
	}
	preset.label = text_of(object, "label")
	if preset.label == "" {
		preset.label = preset.name
	}
	switch text_of(object, "rest_pose") {
	case "T":
		preset.rest_pose = .T
	case "A":
		preset.rest_pose = .A
	}
	switch text_of(object, "up_axis") {
	case "Z":
		preset.up_axis = .Z
	case "X":
		preset.up_axis = .X
	}
	preset.unit_meters = unit_meters(text_of(object, "units"))
	preset.root = text_of(object, "root") == "root_bone" ? .Root_Bone : .Hips
	preset.root_bone = text_of(object, "root_bone")
	if v, found := jsondoc.get(object, "prefixes"); found {
		list, _ := v.(jsondoc.Array)
		prefixes := make([dynamic]string, 0, len(list))
		for item in list {
			if s, is_string := item.(string); is_string {
				append(&prefixes, strings.clone(s))
			}
		}
		preset.prefixes = prefixes[:]
	}
	bones := make([dynamic]domain.Preset_Bone)
	if v, found := jsondoc.get(object, "bones"); found {
		roles, _ := v.(jsondoc.Object)
		for member in roles {
			role, known := domain.role_from_name(member.key)
			if !known {
				continue
			}
			names, _ := member.value.(jsondoc.Array)
			for n in names {
				if s, is_string := n.(string); is_string {
					append(&bones, domain.Preset_Bone{name = strings.clone(s), role = role})
				}
			}
		}
	}
	preset.bones = bones[:]
	twists := make([dynamic]domain.Twist_Bone)
	if v, found := jsondoc.get(object, "twist_bones"); found {
		list, _ := v.(jsondoc.Array)
		for item in list {
			o, is_object_item := item.(jsondoc.Object)
			if !is_object_item {
				continue
			}
			role, known := domain.role_from_name(text_of(o, "role"))
			if known {
				append(&twists, domain.Twist_Bone{name = text_of(o, "name"), role = role})
			}
		}
	}
	preset.twist_bones = twists[:]
	return preset, true
}

@(private)
unit_meters :: proc(units: string) -> f32 {
	switch units {
	case "m":
		return 1
	case "cm":
		return 0.01
	case "mm":
		return 0.001
	case "inch", "in":
		return 0.0254
	}
	return 0
}

@(private)
units_text :: proc(meters: f32) -> string {
	switch meters {
	case 1:
		return "m"
	case 0.01:
		return "cm"
	case 0.001:
		return "mm"
	case 0.0254:
		return "inch"
	}
	return ""
}

// A preset made from a reviewed mapping: each role's bone by name, the rig's
// rest pose, axes and units, its twist bones and where its root motion lives.
preset_from_mapping :: proc(name: string, skeleton: domain.Skeleton, mapping: domain.Bone_Mapping, allocator := context.allocator) -> domain.Preset {
	context.allocator = allocator
	preset := domain.Preset {
		name        = name,
		label       = name,
		user        = true,
		rest_pose   = domain.rest_pose_of(skeleton, mapping),
		up_axis     = skeleton.up_axis,
		unit_meters = skeleton.unit_meters,
	}
	bones := make([dynamic]domain.Preset_Bone)
	for role in domain.Role {
		if b := mapping.bones[role]; b >= 0 {
			append(&bones, domain.Preset_Bone{name = skeleton.bones[b].name, role = role})
		}
	}
	preset.bones = bones[:]
	// Twist bones: named so, under a mapped limb bone, not mapped themselves.
	found := domain.twist_targets(skeleton, mapping, {}, context.temp_allocator)
	twists := make([]domain.Twist_Bone, len(found))
	for t, i in found {
		twists[i] = {name = skeleton.bones[t.bone].name, role = t.role}
	}
	preset.twist_bones = twists
	if hips := mapping.bones[.Hips]; hips >= 0 && skeleton.bones[hips].parent >= 0 {
		root := hips
		for skeleton.bones[root].parent >= 0 {
			root = skeleton.bones[root].parent
		}
		preset.root = .Root_Bone
		preset.root_bone = skeleton.bones[root].name
	}
	return preset
}

preset_to_json :: proc(preset: domain.Preset, allocator := context.allocator) -> string {
	context.allocator = allocator
	o := make(jsondoc.Object)
	jsondoc.set(&o, "name", preset.name)
	jsondoc.set(&o, "label", preset.label)
	prefixes := make(jsondoc.Array)
	for p in preset.prefixes {
		append(&prefixes, p)
	}
	jsondoc.set(&o, "prefixes", prefixes)
	rest := [domain.Rest_Pose]string {
		.Unknown = "unknown",
		.T       = "T",
		.A       = "A",
	}
	axis := [domain.Up_Axis]string {
		.Y = "Y",
		.Z = "Z",
		.X = "X",
	}
	jsondoc.set(&o, "rest_pose", rest[preset.rest_pose])
	jsondoc.set(&o, "up_axis", axis[preset.up_axis])
	jsondoc.set(&o, "units", units_text(preset.unit_meters))
	jsondoc.set(&o, "root", preset.root == .Root_Bone ? string("root_bone") : string("hips"))
	jsondoc.set(&o, "root_bone", preset.root_bone)
	bones := make(jsondoc.Object)
	for b in preset.bones {
		key := domain.ROLE_NAMES[b.role]
		existing, found := jsondoc.get(bones, key)
		list, _ := existing.(jsondoc.Array)
		if !found {
			list = make(jsondoc.Array)
		}
		append(&list, b.name)
		jsondoc.set(&bones, key, list)
	}
	jsondoc.set(&o, "bones", bones)
	twists := make(jsondoc.Array)
	for t in preset.twist_bones {
		item := make(jsondoc.Object)
		jsondoc.set(&item, "name", t.name)
		jsondoc.set(&item, "role", domain.ROLE_NAMES[t.role])
		append(&twists, item)
	}
	jsondoc.set(&o, "twist_bones", twists)
	return jsondoc.to_string(o)
}

// Saves a reviewed mapping as a user preset, replacing the user's preset of
// that name; a shipped preset's name is refused.
retarget_save_preset :: proc(s: Services, name: string, skeleton: domain.Skeleton, mapping: domain.Bone_Mapping) -> (error: string) {
	context.allocator = context.temp_allocator
	file_name := preset_file_name(name)
	if file_name == "" {
		return "a preset needs a name with letters or digits"
	}
	for shipped in SHIPPED_PRESETS {
		if strings.equal_fold(filepath.stem(shipped.name), file_name) {
			return fmt.tprintf("%s is a shipped preset's name; choose another", name)
		}
	}
	folder := user_presets_folder(s)
	if folder == "" || !s.files.make_directory(folder) {
		return "cannot make the presets folder in toolgun's config folder"
	}
	preset := preset_from_mapping(file_name, skeleton, mapping)
	preset.label = name
	text := preset_to_json(preset)
	path := join({folder, strings.concatenate({file_name, ".json"})})
	if !s.files.write_file(path, transmute([]byte)text) {
		return fmt.tprintf("cannot write %s", path)
	}
	return ""
}

// A preset's name as a file name: lower case letters, digits and underscores.
@(private)
preset_file_name :: proc(name: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for c in transmute([]byte)strings.trim_space(name) {
		switch c {
		case 'a' ..= 'z', '0' ..= '9':
			strings.write_byte(&b, c)
		case 'A' ..= 'Z':
			strings.write_byte(&b, c + 32)
		case:
			if strings.builder_len(b) > 0 && !strings.has_suffix(strings.to_string(b), "_") {
				strings.write_byte(&b, '_')
			}
		}
	}
	return strings.trim_right(strings.to_string(b), "_")
}

// ---- targets ------------------------------------------------------------------

// The s&box armatures an install ships, that exist in it.
retarget_sbox_targets :: proc(s: Services, engine_path: string, allocator := context.allocator) -> []Retarget_Target {
	context.allocator = allocator
	known := [?]Retarget_Target {
		{"s&box Human", "addons/citizen/Assets/models/citizen_human/human.vmdl"},
		{"s&box Citizen", "addons/citizen/Assets/models/citizen/citizen.vmdl"},
	}
	targets := make([dynamic]Retarget_Target)
	for t in known {
		path := join({engine_path, t.path})
		if s.files.kind(path) == .File {
			append(&targets, Retarget_Target{name = t.name, path = path})
		}
	}
	return targets[:]
}

// A clip's frames and rate without its keys where the file allows: an FBX's
// Takes record read by byte range, or a DMX's clip list; 0 frames when the
// clip must be loaded for that.
@(private)
take_length :: proc(s: Services, file: string, take: int, fps: f32) -> (frames: int, rate: f32) {
	rate = fps
	clips: []model.Clip_Info
	switch strings.to_lower(filepath.ext(file), context.temp_allocator) {
	case ".fbx":
		range := File_Range{s, file}
		ok: bool
		if clips, ok = fbx.read_takes({read_range, &range}, context.temp_allocator); !ok {
			return
		}
	case ".dmx":
		data, ok := s.files.read_file(file, context.temp_allocator)
		if !ok {
			return
		}
		clips, _ = dmx.read_clip_infos(data, context.temp_allocator)
	}
	if take < 0 || take >= len(clips) {
		return
	}
	frames = clips[take].frames
	if rate <= 0 {
		rate = clips[take].fps
	}
	return
}

@(private)
File_Range :: struct {
	s:    Services,
	path: string,
}

@(private)
read_range :: proc(data: rawptr, offset: i64, size: int, allocator: runtime.Allocator) -> []byte {
	f := (^File_Range)(data)
	bytes, _, _ := f.s.files.read_from(f.path, offset, size, allocator)
	return bytes
}

// Carries a DMX clip's bones into the model's frame and size, found from the
// bones they share in its first frame: an animation DMX's channels need not
// share its skeleton's frame or units (the Citizen's are Y-up while its
// skeleton is Z-up; some in inches, some in centimetres). fit_clip's scale
// then brings it to the model.
@(private)
align_roots :: proc(clip: ^model.Clip, own: ^model.Skeleton, onto: model.Skeleton, scale: f32) {
	if clip.frames == 0 || scale == 0 {
		return
	}
	first := own^
	first.bones = slice.clone(own.bones, context.temp_allocator)
	for &b, i in first.bones {
		b.rest = {clip.translations[i], clip.rotations[i], clip.scales[i]}
	}
	align, found := frame_alignment(onto.bones, first, scale)
	bind := frame_alignment(onto.bones, own^, scale)
	if found {
		own.up_axis, own.front = onto.up_axis, onto.front
	}
	// When the channels share the bind root, a crouch or raised limb
	// must not decide which way is up. Prefer the bind alignment only
	// if it also maps the root rotation onto the model's bind frame.
	for b, i in own.bones {
		if b.parent >= 0 || abs(real(linalg.quaternion_inverse(b.rest.rotation) * clip.rotations[i])) < 0.9999 {
			continue
		}
		j := model.find_bone(onto, b.name)
		if j < 0 || onto.bones[j].parent >= 0 {
			continue
		}
		turn := linalg.quaternion_inverse(onto.bones[j].rest.rotation) * bind.rotation * b.rest.rotation
		if abs(real(turn)) > 0.9999 {
			align.rotation = bind.rotation
		}
		break
	}
	// A body faces any way in its clips, and bends and lies in some, but channels
	// in another frame than the bind lay it down in all of them: where it stands
	// by the bind for a good part, they share it.
	up: [3]f32
	up[onto.up_axis == .X ? 0 : onto.up_axis == .Y ? 1 : 2] = 1
	for b, i in own.bones {
		if b.parent >= 0 || model.find_bone(onto, b.name) < 0 {
			continue
		}
		stands: [2]f32
		for turn, k in ([2]quaternion128{bind.rotation, align.rotation}) {
			for f in 0 ..< clip.frames {
				stands[k] += linalg.dot(model.rotate(turn * clip.rotations[f * clip.bone_count + i] * conj(bind.rotation * b.rest.rotation), up), up)
			}
		}
		if stands[0] > min(.3 * f32(clip.frames), stands[1] - .01 * f32(clip.frames)) {
			align.rotation = bind.rotation
		}
		break
	}
	// A pose is not the rest: keep the clip's own origin, which the model shares.
	align.translation = 0
	// The file's own rest goes along, as fit_clip measures moves from it: first
	// into the channels' units (a DMX skeleton may be in inches, its channels
	// in centimetres), then with them into the model's.
	units := frame_alignment(first.bones, own^, 1).scale.x
	for &b, i in own.bones {
		root := b.parent < 0
		if root {
			b.rest.translation = bind.scale * model.rotate(bind.rotation, b.rest.translation)
			b.rest.rotation = bind.rotation * b.rest.rotation
		} else {
			b.rest.translation *= units * align.scale
		}
		for f in 0 ..< clip.frames {
			o := f * clip.bone_count + i
			if root {
				clip.translations[o] = model.transform_point(align, clip.translations[o] * scale) / scale
				clip.rotations[o] = align.rotation * clip.rotations[o]
			} else {
				clip.translations[o] *= align.scale
			}
		}
	}
}

// Carries an FBX clip exported with another up axis than the model's mesh
// (the M700's Z-up, front -Y animations beside its Y-up, front +Z mesh) into
// the mesh file's frame. The importer lays each file's up axis on Z and its
// front on X (a Y-up, front +Z file by ENGINE_TURN): the clip's roots take
// that turn from the clip's own axes, then back by the mesh's (its up axis
// with FBX's front for it, as the model's skeleton was read).
@(private)
turn_fbx_clip :: proc(clip: ^model.Clip, own: ^model.Skeleton, onto: model.Skeleton, axes: fbx.Axes) {
	unit :: proc(axis, sign: int) -> [3]f32 {
		v: [3]f32
		v[clamp(axis, 0, 2)] = sign < 0 ? -1 : 1
		return v
	}
	// Rows front, up x front, up: front onto X, up onto Z.
	from_file :: proc(front, up: [3]f32) -> quaternion128 {
		side := linalg.cross(up, front)
		return linalg.quaternion_from_matrix3_f32(matrix[3, 3]f32{
			front.x, front.y, front.z,
			side.x, side.y, side.z,
			up.x, up.y, up.z,
		})
	}
	to_engine :: proc(up: model.Up_Axis) -> quaternion128 {
		switch up {
		case .Y:
			return ENGINE_TURN
		case .X:
			// X up onto Z up, a quarter turn about Y.
			return quaternion128(quaternion(x = 0, y = -math.SQRT_TWO / 2, z = 0, w = math.SQRT_TWO / 2))
		case .Z:
		}
		return 1
	}
	if axes.up == axes.front {
		return
	}
	turn := linalg.quaternion_inverse(to_engine(onto.up_axis)) * from_file(unit(axes.front, axes.front_sign), unit(axes.up, axes.up_sign))
	bones := slice.clone(own.bones, context.temp_allocator)
	for &b, i in bones {
		if b.parent >= 0 {
			continue
		}
		b.rest.translation = linalg.quaternion_mul_vector3(turn, b.rest.translation)
		b.rest.rotation = turn * b.rest.rotation
		for f in 0 ..< clip.frames {
			o := f * clip.bone_count + i
			clip.translations[o] = linalg.quaternion_mul_vector3(turn, clip.translations[o])
			clip.rotations[o] = turn * clip.rotations[o]
		}
	}
	own.bones = bones
	own.up_axis, own.front = onto.up_axis, onto.front
}

// The turn of the 24 that map one axis-aligned frame onto another, the size
// and the shift after it that best lay a file's bones onto the same-named
// bones already in the model, both at the model's scale.
@(private)
frame_alignment :: proc(onto: []model.Bone, skeleton: model.Skeleton, scale: f32) -> (best: model.Transform, found: bool) #optional_ok {
	best = model.TRANSFORM_IDENTITY
	target := make([]model.Transform, len(onto), context.temp_allocator)
	model.rest_world({bones = onto}, target)
	source := make([]model.Transform, len(skeleton.bones), context.temp_allocator)
	model.rest_world(skeleton, source)
	pairs := make([dynamic][2][3]f32, context.temp_allocator)
	// The size between them: the median ratio of the shared bones' lengths,
	// which a pose leaves alone save for IK targets and the like. A DMX beside
	// an FBX may already be in the model's units.
	ratios := make([dynamic]f32, context.temp_allocator)
	for b, i in skeleton.bones {
		for o, k in onto {
			if model.same_bone_name(o.name, b.name) {
				append(&pairs, [2][3]f32{source[i].translation * scale, target[k].translation})
				if b.parent >= 0 && o.parent >= 0 {
					// As they are in the model: a scaled armature has its
					// bones' offsets in a unit of its own.
					from := linalg.length(source[i].translation - source[b.parent].translation) * scale
					to := linalg.length(target[k].translation - target[o.parent].translation)
					if from > 1e-4 && to > 1e-4 {
						append(&ratios, to / from)
					}
				}
				break
			}
		}
	}
	if len(pairs) < 3 || len(ratios) == 0 {
		return
	}
	slice.sort(ratios[:])
	size := ratios[len(ratios) / 2]
	if abs(size - 1) < 0.02 {
		size = 1
	}
	centre: [2][3]f32
	for p in pairs {
		centre += p
	}
	centre /= f32(len(pairs))
	best_error := max(f32)
	for basis in quarter_turns() {
		error: f32
		for p in pairs {
			error += linalg.length2(size * (basis * (p[0] - centre[0])) - (p[1] - centre[1]))
		}
		if error < best_error {
			best_error = error
			best = {
				translation = centre[1] - size * (basis * centre[0]),
				rotation    = linalg.quaternion_from_matrix3_f32(basis),
				scale       = size,
			}
		}
	}
	return best, true
}

// The 24 turns that map one axis-aligned frame onto another.
@(private = "file")
quarter_turns :: proc() -> (turns: [24]matrix[3, 3]f32) {
	axes := [3][3]f32{{1, 0, 0}, {0, 1, 0}, {0, 0, 1}}
	at := 0
	for x in 0 ..< 6 {
		for y in 0 ..< 6 {
			if x / 2 == y / 2 {
				continue
			}
			cx := axes[x / 2] * (x % 2 == 0 ? 1 : -1)
			cy := axes[y / 2] * (y % 2 == 0 ? 1 : -1)
			cz := linalg.cross(cx, cy)
			turns[at] = matrix[3, 3]f32{
				cx.x, cy.x, cz.x,
				cx.y, cy.y, cz.y,
				cx.z, cy.z, cz.z,
			}
			at += 1
		}
	}
	return
}

// ---- formats by name and content ----------------------------------------------

// A file's format as the extension the dispatch knows it by: its own, or one
// its first bytes give away when the extension is unknown (a .anm that is
// RenderWare, a renamed .glb).
@(private)
format_of :: proc(path: string, data: []byte) -> string {
	extension := strings.to_lower(filepath.ext(path), context.temp_allocator)
	switch extension {
	case ".fbx", ".glb", ".gltf", ".vrm", ".bvh", ".vmdl", ".mdl", ".dmx", ".obj", ".pmx", ".pmd", ".vmd", ".vpd", ".dff", ".anm", ".an5", ".cba":
		return extension
	}
	head := string(data[:min(len(data), 32)])
	switch {
	case strings.has_prefix(head, "Kaydara FBX Binary"), strings.has_prefix(head, "; FBX"):
		return ".fbx"
	case strings.has_prefix(head, "glTF"):
		return ".glb"
	case strings.has_prefix(head, "HIERARCHY"):
		return ".bvh"
	case ant.is_ant(data):
		return ".cba"
	}
	switch mmd.detect(data) {
	case .PMX:
		return ".pmx"
	case .PMD:
		return ".pmd"
	case .VMD:
		return ".vmd"
	case .VPD:
		return ".vpd"
	case .None:
	}
	switch renderware.detect(data) {
	case .Model:
		return ".dff"
	case .Animation:
		return ".anm"
	case .None:
	}
	return extension
}

// The file beside a motion that gives it a skeleton: an MMD motion's one
// PMX/PMD model that it moves, a RenderWare animation's .dff (beside it or a
// folder up) with enough nodes, an ANT package's joint table (.json) that
// covers its joints; "" when there is none, or the file needs none.
@(private)
companion :: proc(s: Services, path: string, data: []byte) -> string {
	format := format_of(path, data)
	folders := [2]string{filepath.dir(path), filepath.dir(filepath.dir(path))}
	switch format {
	case ".vmd", ".vpd":
		found := ""
		entries, _ := s.files.list_directory(folders[0], context.temp_allocator)
		for e in entries {
			extension := strings.to_lower(filepath.ext(e.name), context.temp_allocator)
			if e.kind != .File || (extension != ".pmx" && extension != ".pmd") {
				continue
			}
			file := join({folders[0], e.name}, context.temp_allocator)
			model_data, ok := s.files.read_file(file, context.temp_allocator)
			if !ok {
				continue
			}
			if _, error := mmd.read(data, model_data, context.temp_allocator); error != "" {
				continue
			}
			if found != "" {
				// Two models fit: the motion's own cannot be told.
				return ""
			}
			found = strings.clone(file)
		}
		return found
	case ".anm", ".an5":
		needed := renderware.animation_nodes(data)
		for folder, depth in folders {
			if depth == 1 && folder == folders[0] {
				break
			}
			entries, _ := s.files.list_directory(folder, context.temp_allocator)
			for e in entries {
				if e.kind != .File || strings.to_lower(filepath.ext(e.name), context.temp_allocator) != ".dff" {
					continue
				}
				file := join({folder, e.name}, context.temp_allocator)
				if model_data, ok := s.files.read_file(file, context.temp_allocator); ok && renderware.model_nodes(model_data) >= max(needed, 1) {
					return strings.clone(file)
				}
			}
		}
	case ".cba":
		entries, _ := s.files.list_directory(folders[0], context.temp_allocator)
		for e in entries {
			if e.kind != .File || strings.to_lower(filepath.ext(e.name), context.temp_allocator) != ".json" {
				continue
			}
			file := join({folders[0], e.name}, context.temp_allocator)
			if table, ok := s.files.read_file(file, context.temp_allocator); ok {
				if _, error := ant.read(data, table, context.temp_allocator); error == "" {
					return strings.clone(file)
				}
			}
		}
	}
	return ""
}

@(private)
read_companion :: proc(s: Services, file: string) -> []byte {
	if file == "" {
		return nil
	}
	data, _ := s.files.read_file(file, context.temp_allocator)
	return data
}

@(private)
MMD_PHYSICS_NOTE :: "MMD rigid-body physics (hair, skirts) is not simulated"

// What a motion was read against, for review.
@(private)
note_companion :: proc(source: ^Retarget_Source, notes: ^[dynamic]string) {
	format := filepath.ext(source.path)
	switch source.kind {
	case .MMD:
		if source.companion != "" {
			append(notes, fmt.aprintf("motion on %s's skeleton", filepath.base(source.companion)))
		} else if strings.equal_fold(format, ".vmd") || strings.equal_fold(format, ".vpd") {
			append(notes, "motion on a standard MMD humanoid: no PMX/PMD beside it moves its bones")
		}
		append(notes, MMD_PHYSICS_NOTE)
	case .RenderWare:
		if source.companion != "" {
			append(notes, fmt.aprintf("animation on %s's skeleton", filepath.base(source.companion)))
		}
	case .ANT:
		if source.companion != "" {
			append(notes, fmt.aprintf("joints named by %s; their rest is each one's first key", filepath.base(source.companion)))
		} else {
			append(notes, "no joint table (.json) beside the package: joints are numbered and unparented")
		}
	case .FBX, .GLTF, .BVH, .VMDL, .MDL, .DMX, .OBJ:
	}
}

// An OBJ (with its MTL and the images it names) as a scene. guess_up turns
// a model taller along Z than along Y upright, as a standing figure is; a
// prop keeps the format's Y up (a long vehicle is not a tall one).
@(private)
open_obj :: proc(s: Services, path: string, data: []byte, guess_up := true, unit := domain.Unit_Said{}) -> (scene: model.Scene, error: string) {
	services := s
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
	absolute := s.files.absolute_path(path, context.temp_allocator)
	c, read_error := obj.read_character(data, filepath.stem(path), absolute, files, guess_up = guess_up, unit_said = unit.meters * 100)
	if read_error != "" {
		return {}, read_error
	}
	return obj.scene_of(c), ""
}
