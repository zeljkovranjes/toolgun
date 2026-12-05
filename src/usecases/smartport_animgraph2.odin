// Smart Port's AnimGraph2 half (humanoid-retargeter's SmartPortAnimGraph2Setup
// and SmartPortModels' AnimGraph2 steps), outside the editor. The library
// samples an AnimGraph2 source's clips through the engine; here they are read
// from their compiled .anim_c (decoded as resource.read_clip2 does, on the
// bones of their .skel_c) or, when a clip comes as an .anim source only, from
// the take its source file holds. Then, as the library does:
//
//   Setup  the target gets its own skeleton (.skel, with the source
//          skeleton's bone masks), a clip (.anim) per animation the source's
//          graph plays, retargeted like the source's sequences, and that
//          graph rebased onto them;
//   Add    an AnimGraph2 target's graph is extended with the added clips,
//          each an .anim on the target's skeleton.
package usecases

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strings"

import "../domain"
import "../formats/dmx"
import "../formats/kv3"
import "../formats/model"
import "../formats/resource"
import "../jsondoc"

// A one-frame clip reports no frame rate, but its DMX needs one.
@(private = "file")
AG2_SINGLE_FRAME_RATE :: 30
// Root motion smaller than this (engine units, degrees) is no root motion: the
// Human's crouch clips drift a tenth of a unit, and extracting that axis would
// take the pelvis' sway along it out of the pose.
@(private = "file")
AG2_MOTION_TOLERANCE :: 1
// A sequence holds the same animation as a clip when its sampled bones are
// this close (engine units, radians): the two compilers compress differently.
@(private = "file")
AG2_POSITION_TOLERANCE :: .05
@(private = "file")
AG2_ROTATION_TOLERANCE :: .01

// An AnimGraph2 clip sampled on the port's source skeleton.
@(private)
Ag2_Clip :: struct {
	frames:       int,
	// Zero for a one-frame clip.
	fps:          f32,
	additive:     bool,
	// Each frame's local transforms in the source skeleton's bone order
	// (deltas for an additive clip); bones the clip lacks keep their rest
	// pose, or no change.
	translations: [][3]f32,
	rotations:    []quaternion128,
	// Which source bones the clip has.
	has:          []bool,
	// Root motion per frame (position, yaw in degrees), nil for none.
	motion:       [][4]f32,
	axes:         Maybe(domain.Animgraph2_Motion),
	// The compiled data, for its events; nil for a clip read from its source.
	compiled:     ^kv3.Node,
}

@(private)
Ag2_Reader :: struct {
	files:     ^Smartport_Files,
	// Compiled skeletons by asset path, lower case.
	skeletons: map[string]^resource.Skeleton2,
}

// A compiled AnimGraph2 skeleton by asset path.
@(private)
ag2_compiled_skeleton :: proc(r: ^Ag2_Reader, path: string) -> (skeleton: ^resource.Skeleton2, error: string) {
	key := strings.to_lower(path)
	if found, ok := r.skeletons[key]; ok {
		return found, ""
	}
	file := compiled_file(r.files, path)
	if file == "" {
		return nil, fmt.aprintf("The AnimGraph2 skeleton %s has no compiled file in the content roots.", path)
	}
	data, ok := r.files.s.files.read_file(file, context.allocator)
	if !ok {
		return nil, fmt.aprintf("cannot read %s", file)
	}
	s, read_error := resource.read_skeleton2(data)
	if read_error != "" {
		return nil, fmt.aprintf("%s: %s", path, read_error)
	}
	skeleton = new_clone(s)
	r.skeletons[key] = skeleton
	return skeleton, ""
}

// The yaw of a rotation in degrees, as s&box's Rotation.Yaw gives it.
@(private = "file")
ag2_yaw :: proc(q: quaternion128) -> f32 {
	x, y, z, w := imag(q), jmag(q), kmag(q), real(q)
	return math.to_degrees(math.atan2(2 * (w * z + x * y), 1 - 2 * (y * y + z * z)))
}

// The axes root motion moves along, or nil when it has none.
@(private = "file")
ag2_motion_axes :: proc(motion: [][4]f32) -> Maybe(domain.Animgraph2_Motion) {
	axes: domain.Animgraph2_Motion
	for m in motion {
		axes.x ||= abs(m.x) > AG2_MOTION_TOLERANCE
		axes.y ||= abs(m.y) > AG2_MOTION_TOLERANCE
		axes.z ||= abs(m.z) > AG2_MOTION_TOLERANCE
		axes.yaw ||= abs(m[3]) > AG2_MOTION_TOLERANCE
	}
	if !axes.x && !axes.y && !axes.z && !axes.yaw {
		return nil
	}
	return axes
}

// An .anim source whose take is in the content roots, parsed; ok false when
// the clip has no source or its take file is missing (a cloud package's
// clips come compiled only).
@(private)
ag2_clip_source :: proc(r: ^Ag2_Reader, animation: string) -> (doc: kv3.Document, ok: bool) {
	text, found := source_text(r.files, animation)
	if !found {
		return {}, false
	}
	parse_error: string
	if doc, parse_error = kv3.parse_document(text); parse_error != "" {
		return {}, false
	}
	return doc, resolve(r.files.s, r.files.roots, kv3.text_of(&doc.root, "m_sourceFilename")) != ""
}

// A clip the source's graph plays, decoded from its compiled file and
// sampled on source.
@(private)
ag2_load_clip :: proc(r: ^Ag2_Reader, animation: string, source: domain.Skeleton) -> (clip: Ag2_Clip, error: string) {
	if compiled := compiled_file(r.files, animation); compiled != "" {
		return ag2_compiled_clip(r, animation, compiled, source)
	}
	return {}, fmt.aprintf("A clip the source graph plays did not load: %s", animation)
}

@(private = "file")
ag2_compiled_clip :: proc(r: ^Ag2_Reader, animation, file: string, source: domain.Skeleton) -> (clip: Ag2_Clip, error: string) {
	data, ok := r.files.s.files.read_file(file, context.allocator)
	if !ok {
		return {}, fmt.aprintf("cannot read %s", file)
	}
	c, read_error := resource.read_clip2(data)
	if read_error != "" {
		return {}, fmt.aprintf("%s: %s", animation, read_error)
	}
	skeleton, skeleton_error := ag2_compiled_skeleton(r, c.skeleton)
	if skeleton_error != "" {
		return {}, skeleton_error
	}
	if c.tracks != len(skeleton.bones) {
		return {}, fmt.aprintf("%s: its %d tracks don't match its skeleton's %d bones", animation, c.tracks, len(skeleton.bones))
	}
	// The synthetic root is the engine's, not the art's.
	tracks := make(map[string]int, len(skeleton.bones), context.temp_allocator)
	for b, i in skeleton.bones {
		if i > 0 || !skeleton.synthetic_root {
			tracks[b.name] = i
		}
	}
	ns := len(source.bones)
	clip = {
		frames       = c.frames,
		fps          = resource.clip2_fps(c),
		additive     = c.additive,
		translations = make([][3]f32, c.frames * ns),
		rotations    = make([]quaternion128, c.frames * ns),
		has          = make([]bool, ns),
		compiled     = new_clone(c.data),
	}
	index := make([]int, ns, context.temp_allocator)
	for b, i in source.bones {
		index[i] = tracks[b.name] or_else -1
		clip.has[i] = index[i] >= 0
	}
	for f in 0 ..< c.frames {
		for b, i in source.bones {
			k := f * ns + i
			if t := index[i]; t >= 0 {
				clip.translations[k] = c.translations[f * c.tracks + t]
				clip.rotations[k] = c.rotations[f * c.tracks + t]
			} else if clip.additive {
				clip.rotations[k] = 1
			} else {
				clip.translations[k] = b.rest.translation
				clip.rotations[k] = b.rest.rotation
			}
		}
	}
	if len(c.root_motion) > 0 {
		motion := make([][4]f32, c.frames)
		for m, f in c.root_motion {
			motion[f] = {m.position.x, m.position.y, m.position.z, ag2_yaw(m.rotation)}
		}
		if clip.axes = ag2_motion_axes(motion); clip.axes != nil {
			clip.motion = motion
		}
	}
	return clip, ""
}

// The scale an .anim's take is imported at: its skeleton's global scale
// times its own import scale (from file units to engine units).
@(private = "file")
ag2_source_scale :: proc(r: ^Ag2_Reader, anim: ^kv3.Node) -> f32 {
	skeleton_path := kv3.text_of(anim, "m_animationSkeletonName")
	if skeleton_path == "" {
		skeleton_path = kv3.text_of(kv3.member(anim, "m_animationSkeletonName"), "Path")
	}
	global: f64 = 1
	if text, found := source_text(r.files, skeleton_path); found {
		if skel, e := kv3.parse_document(text); e == "" {
			global, _ = domain.animgraph2_global_scale(&skel.root)
		}
	} else if compiled_file(r.files, skeleton_path) != "" {
		if skel, e := ag2_compiled_skeleton(r, skeleton_path); e == "" {
			global = f64(skel.global_scale)
		}
	}
	return f32(global * kv3.number_of(anim, "m_flImportScale", 1))
}

// A take of a clip's source file (an asset path), read as the Retargeter
// reads an AnimGraph2 model's clips and turned into engine space, its
// translations scaled by scale, sampled on source. The raw take: the
// compiler's own steps (frame range, motion extraction, additive base,
// alignment) stay with the .anim it is written for.
@(private = "file")
ag2_take_clip :: proc(r: ^Ag2_Reader, asset: string, take: int, scale: f32, source: domain.Skeleton) -> (clip: Ag2_Clip, error: string) {
	s := r.files.s
	file := resolve(s, r.files.roots, asset)
	if file == "" {
		return {}, fmt.aprintf("cannot find %s", asset)
	}
	opened, open_error := retarget_open(s, file, context.allocator, images = false)
	if open_error != "" {
		return {}, fmt.aprintf("%s: %s", asset, open_error)
	}
	pick := -1
	for c, i in opened.clip_sources {
		if c.take == take && pick < 0 {
			pick = i
		}
	}
	if pick < 0 && take == 0 && len(opened.clips) > 0 {
		pick = 0
	}
	if pick < 0 {
		return {}, fmt.aprintf("%s has no take %d", asset, take)
	}
	loaded, load_error := retarget_load_clip(s, opened, pick)
	if load_error != "" {
		return {}, fmt.aprintf("%s: %s", asset, load_error)
	}
	own := domain.engine_space(opened.skeleton)
	turn := quaternion128(1)
	if opened.skeleton.up_axis == .Y {
		turn = quaternion(x = 0.5, y = 0.5, z = 0.5, w = 0.5)
	}
	ns := len(source.bones)
	frames := max(loaded.frames, 1)
	clip = {
		frames       = frames,
		fps          = frames > 1 ? loaded.fps : 0,
		translations = make([][3]f32, frames * ns),
		rotations    = make([]quaternion128, frames * ns),
		has          = make([]bool, ns),
	}
	index := make([]int, ns, context.temp_allocator)
	for b, i in source.bones {
		index[i] = model.find_bone(own, b.name)
		clip.has[i] = index[i] >= 0
	}
	for f in 0 ..< frames {
		for b, i in source.bones {
			k := f * ns + i
			t := index[i]
			if t < 0 || loaded.frames == 0 {
				clip.translations[k] = b.rest.translation
				clip.rotations[k] = b.rest.rotation
				continue
			}
			position := loaded.translations[f * loaded.bone_count + t] * scale
			rotation := loaded.rotations[f * loaded.bone_count + t]
			if own.bones[t].parent < 0 {
				position = model.rotate(turn, position)
				rotation = linalg.normalize(turn * rotation)
			}
			clip.translations[k] = position
			clip.rotations[k] = rotation
		}
	}
	return clip, ""
}

// A clip read from its .anim source (anim): its take retargeted and written
// as a DMX at folder/clips/file.dmx, and the .anim for the target that keeps
// every setting of anim's, the compiler doing its steps again on the
// retargeted take: its source and skeleton are the target's, the bones its
// motion extraction and alignment name are renamed, and its additive base
// clip and alignment clip are retargeted beside it.
@(private = "file")
ag2_port_source_clip :: proc(r: ^Ag2_Reader, anim: kv3.Document, assets, folder, file, skeleton: string, rig: ^domain.Smartport_Rig, bone_names: map[string]string, source, target: domain.Skeleton, written: ^[dynamic]string) -> (out: kv3.Document, error: string) {
	out = {anim.header, kv3.clone(anim.root)}
	root := &out.root
	scale := ag2_source_scale(r, root)
	port :: proc(r: ^Ag2_Reader, asset: string, take: int, scale: f32, assets, folder, name: string, rig: ^domain.Smartport_Rig, source, target: domain.Skeleton, written: ^[dynamic]string) -> (path: string, error: string) {
		clip, clip_error := ag2_take_clip(r, asset, take, scale, source)
		if clip_error != "" {
			return "", clip_error
		}
		path = fmt.aprintf("%s/clips/%s.dmx", folder, name)
		if e := ag2_write_clip_dmx(r.files.s, rig, source, target, clip, 1, join({assets, path})); e != "" {
			return "", e
		}
		append(written, path)
		return path, ""
	}
	dmx_path, dmx_error := port(r, kv3.text_of(root, "m_sourceFilename"), int(kv3.integer_of(root, "m_nTake")), scale, assets, folder, file, rig, source, target, written)
	if dmx_error != "" {
		return {}, dmx_error
	}
	kv3.set(root, "m_sourceFilename", kv3.make_string(dmx_path))
	kv3.set(root, "m_animationSkeletonName", kv3.make_string(skeleton))
	kv3.set(root, "m_nTake", kv3.make_int(0))
	kv3.set(root, "m_flImportScale", kv3.make_double(1))
	if kv3.text_of(root, "m_additiveType") == "RelativeToClip" {
		if base := kv3.text_of(root, "m_additiveBaseFilename"); base != "" {
			path, base_error := port(r, base, int(kv3.integer_of(root, "m_nAdditiveBaseTake")), scale, assets, folder, strings.concatenate({file, "_base"}, context.temp_allocator), rig, source, target, written)
			if base_error != "" {
				return {}, base_error
			}
			kv3.set(root, "m_additiveBaseFilename", kv3.make_string(path))
			kv3.set(root, "m_nAdditiveBaseTake", kv3.make_int(0))
		}
	}
	if align := kv3.text_of(root, "m_alignToClipFilename"); align != "" {
		path, align_error := port(r, align, 0, scale, assets, folder, strings.concatenate({file, "_align"}, context.temp_allocator), rig, source, target, written)
		if align_error != "" {
			return {}, align_error
		}
		kv3.set(root, "m_alignToClipFilename", kv3.make_string(path))
	}
	for key in ([?]string{"m_motionExtractionBone", "m_alignBone"}) {
		if bone := kv3.text_of(root, key); bone != "" {
			if renamed, ok := bone_names[bone]; ok {
				kv3.set(root, key, kv3.make_string(renamed))
			}
		}
	}
	return out, ""
}

// Whether source sequence a (whose additive flag is additive) holds the same
// animation as clip: as additive, as long, and posed the same at its first,
// middle and last frames.
@(private = "file")
ag2_sequence_matches :: proc(m: ^resource.Model, a: resource.Animation, additive: bool, clip: Ag2_Clip) -> bool {
	if additive != clip.additive || max(a.frames, 1) != clip.frames {
		return false
	}
	ns := len(m.bones)
	last := max(clip.frames - 1, 0)
	frame := resource.frame_make(m.bones, len(m.flex), context.temp_allocator)
	for f in ([3]int{0, last / 2, last}) {
		resource.frame_clear(&frame, m.bones)
		resource.decode_frame(a, f, &frame)
		for b in 0 ..< ns {
			if !clip.has[b] {
				continue
			}
			k := f * ns + b
			if linalg.length(frame.positions[b] - clip.translations[k]) > AG2_POSITION_TOLERANCE {
				return false
			}
			if domain.quaternion_angle(frame.rotations[b], clip.rotations[k]) > AG2_ROTATION_TOLERANCE {
				return false
			}
		}
	}
	return true
}

// Writes a clip retargeted with rig (or copied by bone name onto target when
// the skeletons match) as a DMX, its translations divided by units.
@(private)
ag2_write_clip_dmx :: proc(s: Services, rig: ^domain.Smartport_Rig, source, target: domain.Skeleton, clip: Ag2_Clip, units: f32, file: string) -> (error: string) {
	caller := context.allocator
	arena, temp: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil || virtual.arena_init_growing(&temp) != nil {
		return "out of memory"
	}
	defer virtual.arena_destroy(&arena)
	defer virtual.arena_destroy(&temp)
	scratch := virtual.arena_allocator(&arena)
	context.temp_allocator = virtual.arena_allocator(&temp)
	ns := len(source.bones)
	fps := clip.fps > 0 ? clip.fps : AG2_SINGLE_FRAME_RATE
	input := model.Clip {
		fps          = fps,
		frames       = clip.frames,
		bone_count   = ns,
		translations = clip.translations,
		rotations    = clip.rotations,
		scales       = make([][3]f32, clip.frames * ns, scratch),
	}
	for &v in input.scales {
		v = {1, 1, 1}
	}
	skeleton := target
	scale: f32 = 1
	output: model.Clip
	if rig != nil {
		context.allocator = scratch
		output = domain.smartport_transfer(rig, input, clip.additive, scratch)
		context.allocator = caller
		skeleton = rig.target
		scale = rig.motion_scale
	} else {
		nt := len(target.bones)
		output = {
			fps          = fps,
			frames       = clip.frames,
			bone_count   = nt,
			translations = make([][3]f32, clip.frames * nt, scratch),
			rotations    = make([]quaternion128, clip.frames * nt, scratch),
		}
		for b, i in target.bones {
			from := model.find_bone(source, b.name)
			for f in 0 ..< clip.frames {
				k := f * nt + i
				switch {
				case from >= 0:
					output.translations[k] = clip.translations[f * ns + from]
					output.rotations[k] = clip.rotations[f * ns + from]
				case clip.additive:
					output.rotations[k] = 1
				case:
					output.translations[k] = b.rest.translation
					output.rotations[k] = b.rest.rotation
				}
			}
		}
	}
	translations := make([][3]f32, len(output.translations), scratch)
	for t, i in output.translations {
		translations[i] = t / units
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
	if clip.motion != nil {
		motion = make([][4]f32, clip.frames, scratch)
		for m, f in clip.motion {
			p := m.xyz * scale / units
			motion[f] = {p.x, p.y, p.z, m[3]}
		}
	}
	data := dmx.write_recovered_animation({
		skeleton  = skeleton,
		fps       = fps,
		frames    = clip.frames,
		positions = translations,
		rotations = output.rotations,
		motion    = motion,
	}, filepath.stem(file), scratch)
	if !s.files.make_directory(filepath.dir(file)) || !s.files.write_file(file, data) {
		return fmt.aprintf("cannot write %s", file, allocator = caller)
	}
	return ""
}

// A one-frame DMX of skeleton in its bind pose (a model, which a .skel reads
// its bones from), or with every bone at the identity (the base an
// already-additive clip is made relative to).
@(private = "file")
ag2_write_pose_dmx :: proc(s: Services, skeleton: domain.Skeleton, identity: bool, file: string) -> bool {
	n := len(skeleton.bones)
	positions := make([][3]f32, n, context.temp_allocator)
	rotations := make([]quaternion128, n, context.temp_allocator)
	for b, i in skeleton.bones {
		rotations[i] = 1
		if !identity {
			positions[i], rotations[i] = b.rest.translation, b.rest.rotation
		}
	}
	data := dmx.write_recovered_animation({skeleton = skeleton, fps = 1, frames = 1, positions = positions, rotations = rotations, is_model = !identity}, filepath.stem(file), context.temp_allocator)
	return s.files.make_directory(filepath.dir(file)) && s.files.write_file(file, data)
}

// A clip's file name: lower case, like the compiled files the engine writes
// beside them, without the characters file names can't hold.
@(private = "file")
ag2_file_name :: proc(stem: string, used: ^map[string]bool) -> string {
	lower := strings.to_lower(stem)
	out := transmute([]byte)strings.clone(lower)
	for &c in out {
		if c < 0x20 || strings.index_byte(`<>:"/\|?*`, c) >= 0 {
			c = '_'
		}
	}
	file := string(out)
	for suffix := 2; (file in used^); suffix += 1 {
		file = fmt.aprintf("%s_%d", lower, suffix)
	}
	used[file] = true
	return file
}

@(private = "file")
ag2_put_text :: proc(s: Services, written: ^[dynamic]string, assets, path, text: string) -> (error: string) {
	if !write_text_file(s, join({assets, path}, context.temp_allocator), text) {
		return fmt.aprintf("cannot write %s", path)
	}
	append(written, path)
	return ""
}

// The source skeleton's bone masks: its .skel source, else its compiled data.
@(private = "file")
ag2_masks :: proc(r: ^Ag2_Reader, path: string) -> (masks: ^kv3.Node, error: string) {
	if text, ok := source_text(r.files, path); ok {
		doc, parse_error := kv3.parse_document(text)
		if parse_error != "" {
			return nil, fmt.aprintf("%s: %s", path, parse_error)
		}
		return new_clone(doc.root), ""
	}
	if compiled_file(r.files, path) != "" {
		skeleton, skeleton_error := ag2_compiled_skeleton(r, path)
		if skeleton_error != "" {
			return nil, skeleton_error
		}
		return &skeleton.data, ""
	}
	return nil, fmt.aprintf("The source graph's skeleton has no compiled file: %s", path)
}

// The IK goals of an AnimGraph2 graph both bones of which the source model
// has, by its own bone names.
@(private)
ag2_ik_goals :: proc(graph: jsondoc.Value, source: domain.Skeleton, goals: ^map[string]string) -> (error: string) {
	found := make(map[string]string, 8, context.temp_allocator)
	if e := domain.animgraph2_ik_targets(graph, &found); e != "" {
		return e
	}
	fold :: proc(skeleton: domain.Skeleton, name: string) -> int {
		for b, i in skeleton.bones {
			if strings.equal_fold(b.name, name) {
				return i
			}
		}
		return -1
	}
	for goal, effector in found {
		g, e := fold(source, goal), fold(source, effector)
		if g >= 0 && e >= 0 {
			goals[source.bones[g].name] = source.bones[e].name
		}
	}
	return ""
}

// "Use the source's setup" for an AnimGraph2 source: writes the target's
// skeleton and clips under data_folder/animgraph2 and the source's graph
// rebased onto them at graph_path. vmdl is the ported model, whose AnimFiles
// are the source's recovered sequences (sequence_additive their additive
// flags, in m.animations' order): a graph clip one of them already holds plays
// that sequence's file. units divides what the target's modifiers scale.
@(private)
smartport_port_graph2 :: proc(r: ^Ag2_Reader, m: ^resource.Model, graph: jsondoc.Value, vmdl: ^kv3.Document, assets, model_path, data_folder, name, graph_path: string, rig: ^domain.Smartport_Rig, source, target: domain.Skeleton, units: f32, sequence_additive: []bool, written: ^[dynamic]string, progress: ^Smartport_Progress) -> (error: string) {
	s := r.files.s
	folder := fmt.aprintf("%s/animgraph2", data_folder)
	skeleton_path, skeleton_error := domain.animgraph2_skeleton_of(graph)
	if skeleton_error != "" {
		return skeleton_error
	}
	masks, masks_error := ag2_masks(r, skeleton_path)
	if masks_error != "" {
		return masks_error
	}
	out_skeleton := rig != nil ? rig.target : target
	bind := fmt.aprintf("%s/%s_skeleton.dmx", folder, name)
	additive_base := fmt.aprintf("%s/additive_base.dmx", folder)
	skeleton := fmt.aprintf("%s/%s.skel", folder, name)
	if !ag2_write_pose_dmx(s, out_skeleton, false, join({assets, bind})) {
		return fmt.aprintf("cannot write %s", bind)
	}
	append(written, bind)
	if !ag2_write_pose_dmx(s, out_skeleton, true, join({assets, additive_base})) {
		return fmt.aprintf("cannot write %s", additive_base)
	}
	append(written, additive_base)
	bone_names := make(map[string]string)
	if rig != nil {
		bone_names = rig.bone_names
	} else {
		for b in source.bones {
			bone_names[b.name] = b.name
		}
	}
	target_bones := make([]string, len(out_skeleton.bones))
	for b, i in out_skeleton.bones {
		target_bones[i] = b.name
	}
	skel_doc, skel_error := domain.smartport_skeleton2(bind, masks, bone_names, target_bones)
	if skel_error != "" {
		return skel_error
	}
	if e := ag2_put_text(s, written, assets, skeleton, kv3.write_document(skel_doc)); e != "" {
		return e
	}

	sequences := domain.animgraph2_animation_files(&vmdl.root)
	animations := make(map[string]string)
	used := make(map[string]bool, 64, context.temp_allocator)
	list := domain.animgraph2_animations(graph)
	if progress != nil {
		sync_store_total(progress, len(list))
	}
	for animation in list {
		if progress != nil && sync_cancelled(progress) {
			return "Cancelled."
		}
		stem := domain.animgraph2_animation_stem(animation)
		file := ag2_file_name(stem, &used)
		anim := fmt.aprintf("%s/clips/%s.anim", folder, file)
		// A clip whose .anim and take are at hand is ported from them.
		if source_anim, has_source := ag2_clip_source(r, animation); has_source {
			doc, doc_error := ag2_port_source_clip(r, source_anim, assets, folder, file, skeleton, rig, bone_names, source, out_skeleton, written)
			if doc_error != "" {
				return doc_error
			}
			if e := ag2_put_text(s, written, assets, anim, kv3.write_document(doc)); e != "" {
				return e
			}
			animations[animation] = anim
			if progress != nil {
				sync_add_done(progress)
			}
			continue
		}
		clip, clip_error := ag2_load_clip(r, animation, source)
		if clip_error != "" {
			return clip_error
		}
		// A sequence of the source model's with the clip's name and data is
		// already recovered and retargeted.
		clip_source := ""
		import_scale: f64 = 1
		if sequence, ok := sequences[stem]; ok {
			for a, i in m.animations {
				if a.name == stem && ag2_sequence_matches(m, a, sequence_additive[i], clip) {
					clip_source, import_scale = sequence, f64(units)
					break
				}
			}
		}
		if clip_source == "" {
			clip_source = fmt.aprintf("%s/clips/%s.dmx", folder, file)
			if e := ag2_write_clip_dmx(s, rig, source, out_skeleton, clip, 1, join({assets, clip_source})); e != "" {
				return e
			}
			append(written, clip_source)
		}
		// The clip's events (footsteps) are in its compiled data.
		doc := domain.smartport_clip2(clip_source, skeleton, {
			additive_base = clip.additive ? additive_base : "",
			compiled      = clip.compiled,
			motion        = clip.axes,
			import_scale  = import_scale,
		})
		if e := ag2_put_text(s, written, assets, anim, kv3.write_document(doc)); e != "" {
			return e
		}
		animations[animation] = anim
		if progress != nil {
			sync_add_done(progress)
		}
	}
	rebased, rebase_error := domain.smartport_rebase_graph2(graph, model_path, skeleton, animations, bone_names)
	if rebase_error != "" {
		return rebase_error
	}
	return ag2_put_text(s, written, assets, graph_path, jsondoc.to_string(rebased))
}

// Why a target's AnimGraph2 graph can't be extended, or "": AnimGraph2
// compiles a graph only against a skeleton and clips whose source files it
// can read, so a graph on shipped content that comes compiled only can be
// played but not extended.
@(private)
ag2_target_source_error :: proc(f: ^Smartport_Files, graph_path: string, graph: jsondoc.Value) -> string {
	references := make([dynamic]string, context.temp_allocator)
	if skeleton, e := domain.animgraph2_skeleton_of(graph); e == "" {
		append(&references, skeleton)
	}
	append(&references, ..domain.animgraph2_animations(graph, context.temp_allocator))
	missing := make([dynamic]string, context.temp_allocator)
	for path in references {
		if resolve(f.s, f.roots, path) == "" {
			append(&missing, path)
		}
	}
	if len(missing) == 0 {
		return ""
	}
	more := len(missing) > 1 ? fmt.tprintf(" and %d more", len(missing) - 1) : ""
	return fmt.aprintf("The target's AnimGraph2 graph %s plays %s%s, which come compiled only, without source files. AnimGraph2 can't compile a graph against those in this project, so Smart Port can't extend it.", graph_path, missing[0], more)
}

// "Keep the target's setup, add the source's clips" for an AnimGraph2 target:
// each playable clip gets an .anim on the graph's skeleton, from the file its
// recovered sequence plays (in vmdl), and the graph selects them. Writes the
// clips, the guide and the extended graph at graph_path.
@(private)
smartport_extend_graph2_files :: proc(f: ^Smartport_Files, graph: jsondoc.Value, vmdl: ^kv3.Document, assets, model_path, data_folder, graph_path: string, playable: []domain.Smartport_Clip, units: f32, written: ^[dynamic]string) -> (parameter: string, error: string) {
	s := f.s
	skeleton, skeleton_error := domain.animgraph2_skeleton_of(graph)
	if skeleton_error != "" {
		return "", skeleton_error
	}
	text, found := source_text(f, skeleton)
	if !found {
		return "", fmt.aprintf("The graph's skeleton has no source: %s", skeleton)
	}
	skel, parse_error := kv3.parse_document(text)
	if parse_error != "" {
		return "", fmt.aprintf("%s: %s", skeleton, parse_error)
	}
	import_scale, scale_error := domain.animgraph2_clip_import_scale(&skel.root)
	if scale_error != "" {
		return "", scale_error
	}
	// The recovered clips are in the target's source units.
	import_scale *= f64(units)
	files := domain.animgraph2_animation_files(&vmdl.root)
	animations := make(map[string]string)
	for clip in playable {
		file, has := files[clip.name]
		if !has {
			return "", fmt.aprintf("Recovery wrote no animation file for clip %s", clip.name)
		}
		safe := transmute([]byte)strings.clone(clip.name)
		for &c in safe {
			if c < 0x20 || strings.index_byte(`<>:"/\|?*`, c) >= 0 {
				c = '_'
			}
		}
		path := fmt.aprintf("%s/clips/%s.anim", data_folder, string(safe))
		if e := ag2_put_text(s, written, assets, path, kv3.write_document(domain.animgraph2_clip_source(file, skeleton, import_scale))); e != "" {
			return "", e
		}
		animations[clip.name] = path
	}
	extended: jsondoc.Value
	extended, parameter, error = domain.smartport_extend_graph2(graph, model_path, playable, animations)
	if error != "" {
		return
	}
	guide := fmt.aprintf("%s/clips.txt", data_folder)
	if e := ag2_put_text(s, written, assets, guide, smartport_clip_guide2(parameter, playable)); e != "" {
		return "", e
	}
	if e := ag2_put_text(s, written, assets, graph_path, jsondoc.to_string(extended)); e != "" {
		return "", e
	}
	return parameter, ""
}

// The guide written beside an extended AnimGraph2 model: how to select its clips.
smartport_clip_guide2 :: proc(parameter: string, clips: []domain.Smartport_Clip, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "Smart Port added clips (AnimGraph2)\n\nThe original graph is the default (0, \"%s\"). ", domain.SMARTPORT_ORIGINAL_OPTION)
	strings.write_string(&b, "renderer.Set doesn't reach AnimGraph2 parameters: select a clip with the library's bridge, HumanoidRetargeter.Engine.AnimGraphParameters:\n")
	fmt.sbprintf(&b, "AnimGraphParameters.Set(renderer, \"%s\", 1);\nor by its name: AnimGraphParameters.Set(renderer, \"%s\", \"%s\");\n", parameter, parameter, len(clips) > 0 ? clips[0].name : "")
	fmt.sbprintf(&b, "Return to the original graph with AnimGraphParameters.Set(renderer, \"%s\", 0);\n", parameter)
	strings.write_string(&b, "Non-looping clips hold their final frame until you select 0. Set 0 before replaying the same clip.\n")
	strings.write_string(&b, "Additive clips layer over the original graph. Hidden/world-space clips are retained in the model for manual graph editing.\n\n")
	for c, i in clips {
		fmt.sbprintf(&b, "%d: %s (%s%s)", i + 1, c.name, c.additive ? "additive, " : "", c.looping ? "loop" : "one-shot")
		if i + 1 < len(clips) {
			strings.write_byte(&b, '\n')
		}
	}
	return strings.to_string(b)
}

// Whether each animation the graph plays loops: its clip nodes' Loop (false
// for pose nodes and clips no node loops).
@(private)
ag2_looping :: proc(graph: jsondoc.Value, allocator := context.allocator) -> map[string]bool {
	loops := make(map[string]bool, 64, allocator)
	visit :: proc(v: jsondoc.Value, loops: ^map[string]bool) {
		#partial switch x in v {
		case jsondoc.Array:
			for item in x {
				visit(item, loops)
			}
		case jsondoc.Object:
			class, loop := "", false
			data: jsondoc.Value
			for m in x {
				switch m.key {
				case "_class":
					class, _ = m.value.(string)
				case "Loop":
					loop, _ = m.value.(bool)
				case "DefaultVariationData":
					data = m.value
				}
			}
			if class == "AnimationClipNode" {
				if d, ok := data.(jsondoc.Object); ok {
					for m in d {
						if m.key == "AnimationName" {
							if path := domain.animgraph2_reference_path(m.value); path != "" && loop {
								loops[strings.to_lower(path, loops.allocator)] = true
							}
						}
					}
				}
			}
			for m in x {
				visit(m.value, loops)
			}
		}
	}
	visit(graph, &loops)
	return loops
}

// "Keep the target's setup, add the source's clips" for an AnimGraph2 source:
// every clip its graph plays, sampled and retargeted like its sequences, joins
// them as a recovered AnimFile (in the target's source units) under its asset
// name, free among the sequences' names.
@(private)
smartport_graph2_sequences :: proc(r: ^Ag2_Reader, graph: jsondoc.Value, source_doc: ^kv3.Document, assets, data_folder: string, rig: ^domain.Smartport_Rig, source, target: domain.Skeleton, units: f32, clips: ^[dynamic]domain.Smartport_Clip, written: ^[dynamic]string, progress: ^Smartport_Progress) -> (error: string) {
	s := r.files.s
	list := domain.vmdl_list(source_doc, "AnimationList")
	if list == nil {
		node := kv3.make_object()
		kv3.set(&node, "_class", kv3.make_string("AnimationList"))
		kv3.set(&node, "children", kv3.make_array())
		append(&domain.vmdl_nodes(source_doc).items, node)
		list = domain.vmdl_list(source_doc, "AnimationList")
	}
	names := make(map[string]bool, 64, context.temp_allocator)
	for c in clips {
		names[strings.to_lower(c.name, context.temp_allocator)] = true
	}
	used := make(map[string]bool, 64, context.temp_allocator)
	loops := ag2_looping(graph, context.temp_allocator)
	animations := domain.animgraph2_animations(graph)
	if progress != nil {
		sync_store_total(progress, len(animations))
	}
	for animation in animations {
		if progress != nil && sync_cancelled(progress) {
			return "Cancelled."
		}
		clip, clip_error := ag2_load_clip(r, animation, source)
		if clip_error != "" {
			return clip_error
		}
		stem := domain.animgraph2_animation_stem(animation)
		name := stem
		for suffix := 2; (strings.to_lower(name, context.temp_allocator) in names); suffix += 1 {
			name = fmt.aprintf("%s_%d", stem, suffix)
		}
		names[strings.to_lower(name)] = true
		file := fmt.aprintf("%s/source/animgraph2/%s.dmx", data_folder, ag2_file_name(stem, &used))
		if e := ag2_write_clip_dmx(s, rig, source, target, clip, units, join({assets, file})); e != "" {
			return e
		}
		append(written, file)
		looping := loops[strings.to_lower(animation, context.temp_allocator)]
		node := kv3.make_object()
		kv3.set(&node, "_class", kv3.make_string("AnimFile"))
		kv3.set(&node, "name", kv3.make_string(name))
		kv3.set(&node, "source_filename", kv3.make_string(file))
		kv3.set(&node, "fade_in_time", kv3.make_double(.2))
		kv3.set(&node, "fade_out_time", kv3.make_double(.2))
		kv3.set(&node, "looping", kv3.make_bool(looping))
		kv3.set(&node, "delta", kv3.make_bool(clip.additive))
		kv3.set(&node, "worldSpace", kv3.make_bool(false))
		kv3.set(&node, "hidden", kv3.make_bool(false))
		if axes, ok := clip.axes.?; ok {
			motion := kv3.make_object()
			kv3.set(&motion, "_class", kv3.make_string("ExtractMotion"))
			kv3.set(&motion, "extract_tx", kv3.make_bool(axes.x))
			kv3.set(&motion, "extract_ty", kv3.make_bool(axes.y))
			kv3.set(&motion, "extract_tz", kv3.make_bool(axes.z))
			kv3.set(&motion, "extract_rz", kv3.make_bool(axes.yaw))
			kv3.set(&motion, "linear", kv3.make_bool(false))
			kv3.set(&motion, "quadratic", kv3.make_bool(false))
			kv3.set(&motion, "motion_type", kv3.make_string("uniform"))
			children := kv3.make_array()
			append(&children.items, motion)
			kv3.set(&node, "children", children)
		}
		children := kv3.member(list, "children")
		if children == nil || children.kind != .Array {
			kv3.set(list, "children", kv3.make_array())
			children = kv3.member(list, "children")
		}
		append(&children.items, node)
		append(clips, domain.Smartport_Clip{name, looping, clip.additive, false})
		if progress != nil {
			sync_add_done(progress)
		}
	}
	return ""
}

// Which graph drives each side of a port, as Smart Port's window shows it:
// "AnimGraph2 · path", "AnimGraph1 · path", "no graph", or "" when the model
// isn't found yet. The source's is the graph asked for, else the ones its
// compiled model names (an AnimGraph2 .ag first).
smartport_graph_systems :: proc(s: Services, request: Smartport_Request, allocator := context.allocator) -> (source, target: string) {
	context.allocator = allocator
	describe :: proc(path: string) -> string {
		if path == "" {
			return "no graph"
		}
		lower := strings.to_lower(path, context.temp_allocator)
		return fmt.aprintf("%s · %s", strings.has_suffix(lower, ".ag") || strings.has_suffix(lower, ".ag_c") ? "AnimGraph2" : "AnimGraph1", path)
	}
	target_file := strings.trim_space(request.target)
	if s.files.kind(target_file) == .File {
		if data, ok := s.files.read_file(target_file, context.temp_allocator); ok {
			if doc, e := kv3.parse_document(string(data), context.temp_allocator); e == "" {
				graph := kv3.text_of(domain.vmdl_root(&doc), domain.ANIMGRAPH2_VMDL_KEY)
				if graph == "" {
					graph = kv3.text_of(domain.vmdl_root(&doc), "anim_graph_name")
				}
				target = describe(graph)
			}
		}
	}
	if graph := strings.trim_space(request.graph); graph != "" {
		return describe(graph), target
	}
	file := strings.trim_space(request.source)
	if file == "" {
		return "", target
	}
	if s.files.kind(file) == .File {
		if !strings.has_suffix(strings.to_lower(file, context.temp_allocator), "_c") {
			file = strings.concatenate({file, "_c"}, context.temp_allocator)
		}
	} else {
		roots := content_roots(s, s.files.absolute_path(target_file, context.temp_allocator), request.engine)
		file = resolve(s, roots, strings.concatenate({file, "_c"}, context.temp_allocator))
	}
	if file == "" || s.files.kind(file) != .File {
		return "", target
	}
	data, ok := s.files.read_file(file, context.temp_allocator)
	if !ok {
		return "", target
	}
	r, e := resource.read(data, context.temp_allocator)
	if e != "" {
		return "", target
	}
	graph1, graph2 := "", ""
	for ref in r.references {
		lower := strings.to_lower(ref, context.temp_allocator)
		if graph2 == "" && strings.has_suffix(lower, ".ag") {
			graph2 = ref
		}
		if graph1 == "" && strings.has_suffix(lower, ".vanmgrph") {
			graph1 = ref
		}
	}
	return describe(graph2 != "" ? graph2 : graph1), target
}
