package vmdl

import "core:math"
import "core:strconv"
import "core:strings"

import "../kv3"

// Writing ModelDoc files the way s&box's editor and humanoid-retargeter write
// them: a new model (.vmdl) around a mesh file and its clips, clips spliced
// into a model that exists without changing a byte of the rest, AnimGraph2
// clips (.anim) and graphs pointed at them, and materials (.vmat).

// The KV3 headers ModelDoc and AnimGraph2 sources are written with.
MODELDOC_HEADER :: "<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc30:version{8c2d7a91-9c42-4bf0-883a-5a3b1762d4f1} -->"
GENERIC_HEADER :: "<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:generic:version{7412167c-06e9-4698-aff2-e63eb59037e7} -->"

// One AnimFile: a sequence named name playing source's first take, with
// the markup stock clips carry: footstep events, foot-down sync markers (an
// AnimGraph2 clip's) and motion extraction.
Anim_Entry :: struct {
	name:           string,
	// An s&box path (models/x/y.dmx).
	source:         string,
	looping:        bool,
	footsteps:      []Footstep,
	foot_phases:    []Foot_Phase,
	extract_motion: Extract_Motion,
	// A delta, as stock _delta clips are: sequence subtract's pose at
	// subtract_frame taken away (AnimSubtract); "" for none.
	subtract:       string,
	subtract_frame: int,
	// Sequences layered onto this one (AnimAddLayer, Source's $addlayer).
	add_layers:     []string,
	// Adds itself onto the animation stack instead of blending (a layer).
	delta:          bool,
	// The model's rest pose, one frame (AnimBindPose); source is unused.
	bind_pose:      bool,
	// A Prefab pulling in this ModelDoc file's nodes instead (name and the
	// rest unused).
	prefab:         string,
	// Which of Toolgun's commands made it, for a later run of that to know it
	// by; "" for a clip that is the user's from then on. ModelDoc shows a note
	// and the compiler passes over it.
	note:           string,
	// The model lists an AnimFile of this name that has this note: it plays the
	// new file, and what the user set on it stays.
	remade:         bool,
	// The model lists an AnimFile of this name that plays the new file, all of
	// it, from now on: everything else on it stays.
	swapped:        bool,
}

// What the note of a clip Toolgun made begins with.
MADE_NOTE :: "made by toolgun: "

// Root motion taken out of a clip and given to the graph (ModelDoc's
// ExtractMotion, an AnimGraph2 clip's m_bExtractMotion): from bone ("" for
// none), along the axes set; linear evens it out over the clip. Stock
// locomotion extracts x and y from the pelvis.
Extract_Motion :: struct {
	bone:                  string,
	tx, ty, tz, rz, linear: bool,
}

// An AE_FOOTSTEP event as s&box's stock clips write it and SceneModel reads
// it: the foot (0 left, 1 right; what picks the left or right footstep
// sound), the attachment it sounds at ("" for the model's origin) and its
// volume. leg names an animal's leg slot (front-left); "" for a biped.
Footstep :: struct {
	frame:      f32,
	foot:       int,
	attachment: string,
	volume:     f32,
	leg:        string,
}

// Which foot is where (AnimGraph2's CFootEvent), by which clips of
// different lengths are synced.
Foot_Phase_Kind :: enum u8 {
	Left_Foot_Down    = 0,
	Right_Foot_Passing = 1,
	Right_Foot_Down   = 2,
	Left_Foot_Passing = 3,
}

Foot_Phase :: struct {
	frame: f32,
	phase: Foot_Phase_Kind,
}

FOOTSTEP_EVENT :: "AE_FOOTSTEP"

// A model of its own: one mesh file, its materials remapped to .vmat files,
// a scale onto s&box's inches and its clips.
New_Model :: struct {
	mesh_file:  string,
	mesh_name:  string,
	// ModelModifier_ScaleAndMirror's scale; 1 writes none.
	scale:      f32,
	remaps:     []Material_Remap,
	animations: []Anim_Entry,
	// The bone motion is extracted on; the first root.
	root_bone:  string,
	// Poses made of morphs (MorphFrame): s&box's visemes (viseme_AA ...)
	// that lipsync drives, and face poses.
	morph_frames: []Morph_Frame,
	parts:        Export_Parts,
	// AnimGraph2 asset path (.ag), empty for no graph.
	graph:        string,
}

// A pose of morphs at weights, as the Citizen's visemes are written.
Morph_Frame :: struct {
	name:    string,
	note:    string,
	weights: []Morph_Weight,
}

Morph_Weight :: struct {
	morph:  string,
	weight: f32,
}

// ModelDoc identifiers follow the compiler's bone and mesh naming rule:
// replace each byte outside ASCII letters, digits and underscores. File
// paths and material remap keys are not identifiers.
compiled_node_name :: proc(name: string, allocator := context.allocator) -> string {
	out := transmute([]byte)strings.clone(name, allocator)
	for &c in out {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_':
		case:
			c = '_'
		}
	}
	return string(out)
}

write_model :: proc(m: New_Model, allocator := context.allocator) -> string {
	w := Writer {
		b       = strings.builder_make(0, 4096 + len(m.animations) * 900, allocator),
		newline = "\n",
	}
	strings.write_string(&w.b, MODELDOC_HEADER)
	strings.write_string(&w.b, w.newline)
	open_object(&w, "")
	open_object(&w, "rootNode")
	str_member(&w, "_class", "RootNode")
	open_array(&w, "children")

	open_object(&w, "")
	str_member(&w, "_class", "RenderMeshList")
	open_array(&w, "children")
	if len(m.parts.meshes) == 0 {
		model_mesh(&w, m.mesh_file, compiled_node_name(m.mesh_name, context.temp_allocator), false)
	} else {
		for name in m.parts.meshes {
			model_mesh(&w, m.mesh_file, name, true)
		}
	}
	close_array(&w)
	close_object(&w, true)

	// Clips may drive bones no vertex weighs (roots, helpers): ModelDoc
	// would otherwise cull them.
	open_object(&w, "")
	str_member(&w, "_class", "BoneMarkupList")
	raw_member(&w, "children", "[  ]")
	str_member(&w, "bone_cull_type", "None")
	close_object(&w, true)

	if len(m.remaps) > 0 || len(m.parts.skins) > 0 {
		open_object(&w, "")
		str_member(&w, "_class", "MaterialGroupList")
		open_array(&w, "children")
		open_object(&w, "")
		str_member(&w, "_class", "DefaultMaterialGroup")
		model_remaps(&w, m.remaps)
		boolean(&w, "use_global_default", false)
		str_member(&w, "global_default_material", "")
		close_object(&w, true)
		for skin in m.parts.skins {
			open_object(&w, "")
			str_member(&w, "_class", "MaterialGroup")
			str_member(&w, "name", skin.name)
			model_remaps(&w, skin.remaps)
			close_object(&w, true)
		}
		close_array(&w)
		close_object(&w, true)
	}
	if len(m.parts.groups) > 0 {
		model_body_groups(&w, m.parts.groups)
	}
	if len(m.parts.attachments) > 0 {
		model_attachments(&w, m.parts.attachments)
	}

	if m.scale != 1 && m.scale > 0 {
		open_object(&w, "")
		str_member(&w, "_class", "ModelModifierList")
		open_array(&w, "children")
		open_object(&w, "")
		str_member(&w, "_class", "ModelModifier_ScaleAndMirror")
		number(&w, "scale", m.scale)
		boolean(&w, "mirror_x", false)
		boolean(&w, "mirror_y", false)
		boolean(&w, "mirror_z", false)
		boolean(&w, "flip_bone_forward", false)
		boolean(&w, "swap_left_and_right_bones", false)
		close_object(&w, true)
		close_array(&w)
		close_object(&w, true)
	}

	open_object(&w, "")
	str_member(&w, "_class", "AnimationList")
	open_array(&w, "children")
	for a in m.animations {
		anim_file(&w, a, m.root_bone)
	}
	for f in m.morph_frames {
		open_object(&w, "")
		str_member(&w, "_class", "MorphFrame")
		str_member(&w, "name", f.name)
		if f.note != "" {
			str_member(&w, "note", f.note)
		}
		str_member(&w, "activity_name", "")
		number(&w, "activity_weight", 1)
		str_member(&w, "weight_list_name", "")
		number(&w, "fade_in_time", 0.2)
		number(&w, "fade_out_time", 0.2)
		boolean(&w, "looping", false)
		boolean(&w, "delta", false)
		boolean(&w, "worldSpace", false)
		boolean(&w, "hidden", false)
		boolean(&w, "anim_markup_ordered", false)
		boolean(&w, "disable_compression", false)
		boolean(&w, "enable_scale", false)
		if len(f.weights) == 0 {
			raw_member(&w, "morph_weights", "[  ]")
		} else {
			open_array(&w, "morph_weights")
			for mw in f.weights {
				open_object(&w, "")
				str_member(&w, "morph", mw.morph)
				number(&w, "weight", mw.weight)
				close_object(&w, true)
			}
			close_array(&w)
		}
		close_object(&w, true)
	}
	close_array(&w)
	str_member(&w, "default_root_bone_name", m.root_bone)
	close_object(&w, true)

	// The compiler writes the MorphFrames' weights into the model's key
	// values (morph_frames, where lipsync reads its visemes) only when the
	// model has some other key value: alone they are dropped. nav_data at
	// its default is one that changes nothing.
	if len(m.morph_frames) > 0 {
		open_object(&w, "")
		str_member(&w, "_class", "GameDataList")
		open_array(&w, "children")
		open_object(&w, "")
		str_member(&w, "_class", "GenericGameData")
		str_member(&w, "game_class", "nav_data")
		open_object(&w, "game_keys")
		boolean(&w, "nav_attribute_avoid", false)
		close_object(&w, false)
		close_object(&w, true)
		close_array(&w)
		close_object(&w, true)
	}

	close_array(&w)
	str_member(&w, "model_archetype", "")
	str_member(&w, "primary_associated_entity", "")
	str_member(&w, "anim_graph_name", "")
	if m.graph != "" {
		key_line(&w, "animation_graph_name")
		strings.write_string(&w.b, "resource:")
		quoted_value(&w, m.graph)
		strings.write_string(&w.b, w.newline)
	}
	str_member(&w, "base_model_name", "")
	close_object(&w, false)
	close_object(&w, false)
	return strings.to_string(w.b)
}

// A model's text with clips added to its own AnimationList (made at the end
// of its root's children when it has none): before the list's end, or for
// the entry named replace, in that AnimFile's place, or into the AnimFile an
// earlier run made. Every other byte stays.
// error says what stood in the way; nothing is changed then.
splice_animations :: proc(text: string, entries: []Anim_Entry, replace: string, root_bone: string, allocator := context.allocator) -> (result: string, error: string) {
	context.allocator = allocator
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return "", parse_error
	}
	node, _, found := member_of(root, "rootNode")
	if !found {
		return "", "VMDL: no rootNode"
	}
	children, children_member, has_children := member_of(node, "children")
	if !has_children {
		return "", "VMDL: its root has no children list"
	}
	newline := strings.contains(text, "\r\n") ? "\r\n" : "\n"
	children_start, _, span_ok := kv3.member_span(text, children_member)
	if !span_ok {
		return "", "VMDL: its root's children cannot be located"
	}
	items, children_close, items_ok := kv3.item_spans(text, children_start, context.temp_allocator)
	list_items, _ := children.(kv3.Array)
	if !items_ok || len(items) != len(list_items) {
		return "", "VMDL: its root's children cannot be located"
	}
	list_at := -1
	for item, i in list_items {
		if kv3.get_string(item, "_class") == "AnimationList" {
			list_at = i
			break
		}
	}

	edits := make([dynamic]Edit, context.temp_allocator)
	added := make([dynamic]Anim_Entry, 0, len(entries), context.temp_allocator)
	for e in entries {
		if replace != "" && strings.equal_fold(e.name, replace) {
			continue
		}
		if e.remade || e.swapped {
			span: [2]int
			ok := list_at >= 0
			if ok {
				span, ok = find_anim_file(text, list_items[list_at], e.name)
			}
			if !ok {
				return "", strings.concatenate({"VMDL: it lists no AnimFile named ", e.name, " of its own"})
			}
			append(&edits, Edit{span[0], span[1], e.swapped ? swapped(text[span[0]:span[1]], e.source) : remade(text[span[0]:span[1]], e, newline)})
			continue
		}
		append(&added, e)
	}
	if replace != "" {
		if list_at < 0 {
			return "", strings.concatenate({"VMDL: it lists no animation ", replace})
		}
		span, ok := find_anim_file(text, list_items[list_at], replace)
		if !ok {
			return "", strings.concatenate({"VMDL: it lists no AnimFile named ", replace, " of its own"})
		}
		replacement: Anim_Entry
		for e in entries {
			if strings.equal_fold(e.name, replace) {
				replacement = e
			}
		}
		w := Writer {
			b       = strings.builder_make(context.temp_allocator),
			newline = newline,
			indent  = line_indent(text, span[0]),
			inline  = true,
		}
		anim_file(&w, replacement, root_bone, last_comma = false)
		append(&edits, Edit{span[0], span[1], strings.to_string(w.b)})
	}

	if len(added) > 0 {
		if list_at >= 0 {
			list := list_items[list_at]
			_, anim_member, has := member_of(list, "children")
			if !has {
				return "", "VMDL: its AnimationList has no children list"
			}
			// The members' offsets are in the whole text, as the list was parsed with it.
			start, _, ok := kv3.member_span(text, anim_member)
			if !ok {
				return "", "VMDL: its AnimationList cannot be located"
			}
			list_spans, close, spans_ok := kv3.item_spans(text, start, context.temp_allocator)
			if !spans_ok {
				return "", "VMDL: its AnimationList cannot be located"
			}
			append(&edits, insertion(text, start, close, list_spans, newline, proc(w: ^Writer, data: rawptr) {
				a := (^Added)(data)
				for e in a.entries {
					anim_file(w, e, a.root_bone)
				}
			}, &Added{added[:], root_bone}))
		} else {
			append(&edits, insertion(text, children_start, children_close, items, newline, proc(w: ^Writer, data: rawptr) {
				a := (^Added)(data)
				open_object(w, "")
				str_member(w, "_class", "AnimationList")
				open_array(w, "children")
				for e in a.entries {
					anim_file(w, e, a.root_bone)
				}
				close_array(w)
				str_member(w, "default_root_bone_name", a.root_bone)
				close_object(w, true)
			}, &Added{added[:], root_bone}))
		}
	}
	return apply(text, edits[:]), ""
}

// An AnimFile an earlier run made, playing what this one did: its file, and the
// children that came with it or were found in it.
@(private = "file")
remade :: proc(text: string, a: Anim_Entry, newline: string) -> string {
	a := a
	return with_children(with_members(text, {{"source_filename", quoted(a.source)}}), a.note, came_with_clip, has_children(a), newline, proc(w: ^Writer, data: rawptr) {
		anim_children(w, (^Anim_Entry)(data)^)
	}, &a)
}

// An AnimFile playing other frames in place of its own, which were cut, turned
// round or given their rate as it was read: the new ones have that in them.
@(private = "file")
swapped :: proc(text, source: string) -> string {
	return with_members(text, {{"source_filename", quoted(source)}, {"start_frame", "-1"}, {"end_frame", "-1"}, {"framerate", "-1"}, {"take", "0"}, {"reverse", "false"}})
}

@(private = "file")
quoted :: proc(value: string) -> string {
	w := Writer{b = strings.builder_make(context.temp_allocator)}
	quoted_value(&w, value)
	return strings.to_string(w.b)
}

// A node's text with the members it has of these names given other values.
@(private = "file")
with_members :: proc(text: string, members: [][2]string) -> string {
	node, _ := kv3.parse(text, context.temp_allocator)
	edits := make([dynamic]Edit, context.temp_allocator)
	for m in members {
		if _, member, has := member_of(node, m[0]); has {
			if start, end, ok := kv3.member_span(text, member); ok {
				append(&edits, Edit{start, end, m[1]})
			}
		}
	}
	return apply(text, edits[:], context.temp_allocator)
}

// The names of the AnimFiles and other named nodes a model's own text lists
// in its AnimationList (prefabs it pulls in not included), and whether each is
// an AnimFile.
Listed_Node :: struct {
	name:      string,
	class:     string,
	note:      string,
	source:    string,
}

listed_animations :: proc(text: string, allocator := context.allocator) -> (nodes: []Listed_Node, error: string) {
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return nil, parse_error
	}
	out := make([dynamic]Listed_Node, allocator)
	node := kv3.get(root, "rootNode")
	for child in kv3.get_array(node, "children") {
		if kv3.get_string(child, "_class") == "AnimationList" {
			collect_named(kv3.get_array(child, "children"), &out, allocator)
		}
	}
	return out[:], ""
}

@(private)
collect_named :: proc(items: kv3.Array, out: ^[dynamic]Listed_Node, allocator := context.allocator) {
	for item in items {
		class := kv3.get_string(item, "_class")
		if name := kv3.get_string(item, "name"); name != "" {
			append(out, Listed_Node{strings.clone(name, allocator), strings.clone(class, allocator), strings.clone(kv3.get_string(item, "note"), allocator), strings.clone(kv3.get_string(item, "source_filename"), allocator)})
		}
		if class == "Folder" {
			collect_named(kv3.get_array(item, "children"), out, allocator)
		}
	}
}

// An AnimGraph2 clip (.anim): source's first take on skeleton (a .skel),
// its translations scaled by scale, with the entry's markup.
Clip_Document :: struct {
	source:   string,
	skeleton: string,
	scale:    f32,
	entry:    Anim_Entry,
	// An additive clip (m_additiveType): "" for none, "RelativeToFrame"
	// (base_frame of this clip), "RelativeToSkeleton" (the skeleton's rest),
	// or "RelativeToClip" (base_frame of base_source's take base_take).
	additive:    string,
	base_source: string,
	base_take:   int,
	base_frame:  int,
}

write_clip_document :: proc(d: Clip_Document, allocator := context.allocator) -> string {
	w := Writer {
		b       = strings.builder_make(0, 1024 + 300 * (len(d.entry.footsteps) + len(d.entry.foot_phases)), allocator),
		newline = "\n",
	}
	strings.write_string(&w.b, GENERIC_HEADER)
	strings.write_string(&w.b, w.newline)
	open_object(&w, "")
	str_member(&w, "_class", "CClipDocument")
	str_member(&w, "m_sourceFilename", d.source)
	str_member(&w, "m_animationSkeletonName", d.skeleton)
	number(&w, "m_nTake", 0)
	number(&w, "m_nStartFrame", -1)
	number(&w, "m_nEndFrame", -1)
	number(&w, "m_flImportScale", d.scale)
	switch d.additive {
	case "":
		str_member(&w, "m_additiveType", "None")
	case "RelativeToClip":
		str_member(&w, "m_additiveType", d.additive)
		str_member(&w, "m_additiveBaseFilename", d.base_source)
		number(&w, "m_nAdditiveBaseTake", f32(d.base_take))
		number(&w, "m_nAdditiveBaseStartFrame", -1)
		number(&w, "m_nAdditiveBaseEndFrame", -1)
		number(&w, "m_nAdditiveBaseFrameIdx", f32(d.base_frame))
	case "RelativeToFrame":
		str_member(&w, "m_additiveType", d.additive)
		number(&w, "m_nAdditiveBaseFrameIdx", f32(d.base_frame))
	case:
		str_member(&w, "m_additiveType", d.additive)
	}
	if e := d.entry.extract_motion; e.bone != "" {
		boolean(&w, "m_bExtractMotion", true)
		str_member(&w, "m_motionExtractionBone", e.bone)
		boolean(&w, "m_bExtractMotionTX", e.tx)
		boolean(&w, "m_bExtractMotionTY", e.ty)
		boolean(&w, "m_bExtractMotionTZ", e.tz)
		boolean(&w, "m_bExtractMotionRZ", e.rz)
		boolean(&w, "m_bExtractMotionLinear", e.linear)
		boolean(&w, "m_bExtractMotionQuadratic", false)
		str_member(&w, "m_motionExtractionType", "Single")
	}
	if len(d.entry.footsteps) > 0 || len(d.entry.foot_phases) > 0 {
		open_array(&w, "m_eventTracks")
		if len(d.entry.foot_phases) > 0 {
			open_object(&w, "")
			str_member(&w, "m_eventClassName", "CFootEvent")
			boolean(&w, "m_bIsSyncTrack", false)
			boolean(&w, "m_bIsDisabled", false)
			open_array(&w, "m_events")
			for p in d.entry.foot_phases {
				open_object(&w, "")
				number(&w, "m_startTime", p.frame)
				number(&w, "m_duration", 0)
				number(&w, "m_phase", f32(p.phase))
				close_object(&w, true)
			}
			close_array(&w)
			close_object(&w, true)
		}
		if len(d.entry.footsteps) > 0 {
			open_object(&w, "")
			str_member(&w, "m_eventClassName", "CGenericEvent")
			boolean(&w, "m_bIsSyncTrack", false)
			boolean(&w, "m_bIsDisabled", false)
			open_array(&w, "m_events")
			for f in d.entry.footsteps {
				open_object(&w, "")
				str_member(&w, "m_name", FOOTSTEP_EVENT)
				number(&w, "m_startTime", f.frame)
				number(&w, "m_duration", 0)
				open_object(&w, "m_eventData")
				if f.attachment != "" {
					str_member(&w, "attachment", f.attachment)
				}
				number(&w, "Foot", f32(f.foot))
				number(&w, "volume", f.volume)
				if f.leg != "" {
					str_member(&w, "leg", f.leg)
				}
				close_object(&w, false)
				close_object(&w, true)
			}
			close_array(&w)
			close_object(&w, true)
		}
		close_array(&w)
	}
	number(&w, "m_flImportFrameRate", -1)
	close_object(&w, false)
	return strings.to_string(w.b)
}

// A random (version 4) GUID's text, lower case as s&box writes it, from 16
// random bytes.
guid_text :: proc(random: [16]byte, allocator := context.allocator) -> string {
	hex := "0123456789abcdef"
	b := random
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	out := make([]byte, 36, allocator)
	o := 0
	for v, i in b {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			out[o] = '-'
			o += 1
		}
		out[o], out[o + 1] = hex[v >> 4], hex[v & 15]
		o += 2
	}
	return string(out)
}

// The .meta file beside a resource giving it its GUID, by which AnimGraph2
// graphs reference it ({"Id": guid, "Path": ...}), as the editor writes it.
write_resource_meta :: proc(guid: string, allocator := context.allocator) -> string {
	return strings.concatenate({"{\n  \"guid\": \"", guid, "\"\n}"}, allocator)
}

// An AnimGraph2 graph (.ag, JSON) with every clip and pose node playing an
// animation named stem (models/x/walk.anim for "walk") pointed at anim
// instead; count says how many. A reference is a path or a resource object
// ({"Id": ..., "Path": ...}); each becomes the object the s&box editor writes,
// {"Id": id, "Path": anim}, id being the GUID anim's .meta gives it (see
// write_resource_meta), laid out as the graph's own. The rest of the text
// stays as it is.
repoint_graph :: proc(text, stem, anim, id: string, allocator := context.allocator) -> (result: string, count: int) {
	KEY :: `"AnimationName"`
	edits := make([dynamic]Edit, context.temp_allocator)
	newline := strings.contains(text, "\r\n") ? "\r\n" : "\n"
	at := 0
	for {
		i := strings.index(text[at:], KEY)
		if i < 0 {
			break
		}
		at += i + len(KEY)
		k := skip_json_space(text, at)
		if k >= len(text) || text[k] != ':' {
			continue
		}
		k = skip_json_space(text, k + 1)
		if k >= len(text) {
			break
		}
		value, start, end := "", k, k
		switch text[k] {
		case '"':
			value, end = json_string(text, k)
		case '{':
			// The object's end, and its "Path".
			depth := 0
			scan: for end < len(text) {
				switch text[end] {
				case '"':
					_, end = json_string(text, end)
					continue scan
				case '{':
					depth += 1
				case '}':
					depth -= 1
				}
				end += 1
				if depth == 0 {
					break scan
				}
			}
			if p := strings.index(text[start:end], `"Path"`); p >= 0 {
				q := skip_json_space(text, start + p + len(`"Path"`))
				if q < end && text[q] == ':' {
					q = skip_json_space(text, q + 1)
					if q < end && text[q] == '"' {
						value, _ = json_string(text, q)
					}
				}
			}
		case:
			continue
		}
		at = max(end, at)
		name := value
		if slash := strings.last_index_any(name, `/\`); slash >= 0 {
			name = name[slash + 1:]
		}
		if dot := strings.last_index_byte(name, '.'); dot >= 0 {
			name = name[:dot]
		}
		if value != "" && strings.equal_fold(name, stem) {
			// The key line's indentation, and the object one level (two
			// spaces, as the editor writes) deeper.
			line := strings.last_index_byte(text[:start], '\n') + 1
			indent := line
			for indent < start && (text[indent] == ' ' || text[indent] == '\t') {
				indent += 1
			}
			pad := text[line:indent]
			object := strings.concatenate({"{", newline, pad, `  "Id": "`, id, `",`, newline, pad, `  "Path": "`, anim, `"`, newline, pad, "}"}, context.temp_allocator)
			append(&edits, Edit{start, end, object})
		}
	}
	return apply(text, edits[:], allocator), len(edits)
}

// A JSON string at text[at] (its quote): its raw content and the offset past it.
@(private)
json_string :: proc(text: string, at: int) -> (value: string, end: int) {
	end = at + 1
	for end < len(text) && text[end] != '"' {
		end += text[end] == '\\' ? 2 : 1
	}
	end = min(end, len(text))
	return text[at + 1:end], min(end + 1, len(text))
}

@(private)
skip_json_space :: proc(text: string, at: int) -> int {
	k := at
	for k < len(text) && (text[k] == ' ' || text[k] == '\t' || text[k] == '\r' || text[k] == '\n') {
		k += 1
	}
	return k
}

// What a .vmat holds for a material toolgun writes: complex.shader with a
// colour texture or tint, and its alpha.
Material_Spec :: struct {
	// s&box paths; "" for none.
	color:        string,
	translucency: string,
	opacity:      Maybe(f32),
	// Linear, as a model file states it.
	tint:         [3]f32,
	metal_rough:  Maybe([2]f32),
	// The other maps, s&box paths. Where metalness or roughness has none its
	// number in metal_rough counts.
	normal:       string,
	roughness:    string,
	metalness:    string,
	occlusion:    string,
	// The glow: a map ("" for the whole surface), its sRGB tint and its
	// brightness in stops. A black tint is no glow.
	glow:         string,
	glow_tint:    [3]f32,
	glow_stops:   f32,
	alpha_test:   bool,
	cutoff:       f32,
	translucent:  bool,
	double_sided: bool,
	// Where it came from, for the comment on top.
	note:         string,
}

linear_to_srgb :: proc(c: f32) -> f32 {
	v := clamp(c, 0, 1)
	return v <= 0.0031308 ? v * 12.92 : 1.055 * math.pow(v, 1 / 2.4) - 0.055
}

srgb_to_linear :: proc(c: f32) -> f32 {
	return c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4)
}

write_material :: proc(m: Material_Spec, allocator := context.allocator) -> string {
	b := strings.builder_make(0, 512, allocator)
	buffer: [64]byte
	if m.note != "" {
		strings.write_string(&b, "// ")
		strings.write_string(&b, m.note)
		strings.write_byte(&b, '\n')
	}
	strings.write_string(&b, "Layer0\n{\n\tshader \"shaders/complex.shader\"\n")
	if m.alpha_test {
		strings.write_string(&b, "\tF_ALPHA_TEST 1\n\tg_flAlphaTestReference \"")
		strings.write_string(&b, format_number(buffer[:], m.cutoff > 0 ? m.cutoff : 0.5))
		strings.write_string(&b, "\"\n")
	}
	if m.translucent {
		strings.write_string(&b, "\tF_TRANSLUCENT 1\n")
		if opacity, ok := m.opacity.?; ok && opacity != 1 {
			strings.write_string(&b, "\tg_flOpacityScale \"")
			strings.write_string(&b, format_number(buffer[:], opacity))
			strings.write_string(&b, "\"\n")
		}
	}
	if m.double_sided {
		strings.write_string(&b, "\tF_RENDER_BACKFACES 1\n")
	}
	if m.metalness != "" {
		strings.write_string(&b, "\tF_METALNESS_TEXTURE 1\n")
	}
	glows := m.glow_tint != {}
	if glows {
		strings.write_string(&b, "\tF_SELF_ILLUM 1\n")
	}
	if m.color != "" {
		strings.write_string(&b, "\tTextureColor \"")
		strings.write_string(&b, m.color)
		strings.write_string(&b, "\"\n")
	}
	// Both are gamma encoded. Without a texture the colour takes its place:
	// the one the shader has of its own is grey.
	if m.color == "" || m.tint != {1, 1, 1} {
		strings.write_string(&b, m.color == "" ? "\tTextureColor \"[" : "\tg_vColorTint \"[")
		for c, i in m.tint {
			if i > 0 {
				strings.write_byte(&b, ' ')
			}
			strings.write_string(&b, format_number(buffer[:], linear_to_srgb(c)))
		}
		strings.write_string(&b, " 1.000000]\"\n")
	}
	if m.translucency != "" {
		strings.write_string(&b, "\tTextureTranslucency \"")
		strings.write_string(&b, m.translucency)
		strings.write_string(&b, "\"\n")
	}
	texture_line :: proc(b: ^strings.Builder, field, path: string) {
		strings.write_byte(b, '\t')
		strings.write_string(b, field)
		strings.write_string(b, " \"")
		strings.write_string(b, path)
		strings.write_string(b, "\"\n")
	}
	texture_line(&b, "TextureNormal", m.normal != "" ? m.normal : "materials/default/default_normal.tga")
	factors, constant := m.metal_rough.?
	if m.metalness != "" {
		texture_line(&b, "TextureMetalness", m.metalness)
	} else if constant {
		// Without F_METALNESS_TEXTURE s&box reads this number, not a texture.
		strings.write_string(&b, "\tg_flMetalness \"")
		strings.write_string(&b, format_number(buffer[:], factors[0]))
		strings.write_string(&b, "\"\n")
	}
	if m.roughness == "" && constant {
		strings.write_string(&b, "\tTextureRoughness \"[")
		for _ in 0 ..< 3 {
			strings.write_string(&b, format_number(buffer[:], factors[1]))
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, "0]\"\n")
	} else {
		texture_line(&b, "TextureRoughness", m.roughness != "" ? m.roughness : "materials/default/default_rough.tga")
	}
	if m.occlusion != "" {
		texture_line(&b, "TextureAmbientOcclusion", m.occlusion)
	}
	if glows {
		strings.write_string(&b, "\tg_flSelfIllumAlbedoFactor \"0\"\n\tg_flSelfIllumScale \"1\"\n\tg_flSelfIllumBrightness \"")
		strings.write_string(&b, format_number(buffer[:], m.glow_stops))
		strings.write_string(&b, "\"\n\tg_vSelfIllumTint \"[")
		for c in m.glow_tint {
			strings.write_string(&b, format_number(buffer[:], c))
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, "1]\"\n")
		texture_line(&b, "TextureSelfIllumMask", m.glow != "" ? m.glow : "[1 1 1 0]")
	}
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

// ---- splicing ----------------------------------------------------------------

@(private)
Edit :: struct {
	start, end: int,
	text:       string,
}

@(private)
Added :: struct {
	entries:   []Anim_Entry,
	root_bone: string,
}

// text with each edit's span replaced; edits do not overlap.
@(private)
apply :: proc(text: string, edits: []Edit, allocator := context.allocator) -> string {
	ordered := edits
	for i in 1 ..< len(ordered) {
		for k := i; k > 0 && ordered[k].start < ordered[k - 1].start; k -= 1 {
			ordered[k], ordered[k - 1] = ordered[k - 1], ordered[k]
		}
	}
	size := len(text)
	for e in ordered {
		size += len(e.text) - (e.end - e.start)
	}
	b := strings.builder_make(0, size, allocator)
	at := 0
	for e in ordered {
		strings.write_string(&b, text[at:e.start])
		strings.write_string(&b, e.text)
		at = e.end
	}
	strings.write_string(&b, text[at:])
	return strings.to_string(b)
}

// New items at the end of the array whose '[' is at open and ']' at close:
// after its last item and that item's comma, on lines of their own, indented as
// the array's items are.
@(private)
insertion :: proc(text: string, open, close: int, items: [][2]int, newline: string, write: proc(w: ^Writer, data: rawptr), data: rawptr) -> Edit {
	indent := line_indent(text, open)
	item_indent := strings.concatenate({indent, "\t"}, context.temp_allocator)
	w := Writer {
		b       = strings.builder_make(context.temp_allocator),
		newline = newline,
		indent  = item_indent,
	}
	if len(items) == 0 {
		// "[  ]" or an empty block: the items and the closing bracket on lines of their own.
		strings.write_string(&w.b, newline)
		write(&w, data)
		strings.write_string(&w.b, indent)
		return {open + 1, close, strings.to_string(w.b)}
	}
	at := items[len(items) - 1][1]
	k := at
	for k < close && (text[k] == ' ' || text[k] == '\t') {
		k += 1
	}
	if k < close && text[k] == ',' {
		at = k + 1
	} else {
		strings.write_byte(&w.b, ',')
	}
	strings.write_string(&w.b, newline)
	write(&w, data)
	// The text after the last item kept its line break before the bracket;
	// the one written last is dropped so lines do not double.
	written := strings.to_string(w.b)
	written = strings.trim_suffix(written, newline)
	return {at, at, written}
}

// The span of the AnimFile named name inside an AnimationList (through its
// folders), in text.
@(private)
find_anim_file :: proc(text: string, list: kv3.Value, name: string) -> (span: [2]int, ok: bool) {
	_, member, has := member_of(list, "children")
	if !has {
		return
	}
	start, _, located := kv3.member_span(text, member)
	if !located {
		return
	}
	spans, _, spans_ok := kv3.item_spans(text, start, context.temp_allocator)
	items := kv3.get_array(list, "children")
	if !spans_ok || len(spans) != len(items) {
		return
	}
	for item, i in items {
		switch kv3.get_string(item, "_class") {
		case "AnimFile":
			if strings.equal_fold(kv3.get_string(item, "name"), name) {
				return spans[i], true
			}
		case "Folder":
			if inner, found := find_anim_file(text, item, name); found {
				return inner, true
			}
		}
	}
	return
}

@(private)
member_of :: proc(v: kv3.Value, key: string) -> (value: kv3.Value, member: kv3.Member, ok: bool) {
	o, is_object := v.(kv3.Object)
	if !is_object {
		return
	}
	for m in o {
		if m.key == key {
			return m.value, m, true
		}
	}
	return
}

// The spaces and tabs a line starts with, for the line holding at.
@(private)
line_indent :: proc(text: string, at: int) -> string {
	start := at
	for start > 0 && text[start - 1] != '\n' {
		start -= 1
	}
	end := start
	for end < len(text) && (text[end] == '\t' || text[end] == ' ') {
		end += 1
	}
	return text[start:end]
}

// ---- KV3 text -----------------------------------------------------------------

@(private)
Writer :: struct {
	b:       strings.Builder,
	newline: string,
	indent:  string,
	depth:   int,
	// The first line is already indented (it replaces a node in place).
	inline:  bool,
}

@(private)
start_line :: proc(w: ^Writer) {
	if w.inline {
		w.inline = false
		return
	}
	strings.write_string(&w.b, w.indent)
	for _ in 0 ..< w.depth {
		strings.write_byte(&w.b, '\t')
	}
}

@(private)
key_line :: proc(w: ^Writer, key: string) {
	start_line(w)
	strings.write_string(&w.b, key)
	strings.write_string(&w.b, " = ")
}

@(private)
str_member :: proc(w: ^Writer, key, value: string) {
	key_line(w, key)
	quoted_value(w, value)
	strings.write_string(&w.b, w.newline)
}

@(private)
quoted_value :: proc(w: ^Writer, value: string) {
	strings.write_byte(&w.b, '"')
	for i in 0 ..< len(value) {
		c := value[i]
		if c == '"' || c == '\\' {
			strings.write_byte(&w.b, '\\')
		}
		strings.write_byte(&w.b, c)
	}
	strings.write_byte(&w.b, '"')
}

@(private)
raw_member :: proc(w: ^Writer, key, value: string) {
	key_line(w, key)
	strings.write_string(&w.b, value)
	strings.write_string(&w.b, w.newline)
}

@(private)
boolean :: proc(w: ^Writer, key: string, value: bool) {
	raw_member(w, key, value ? "true" : "false")
}

@(private)
number :: proc(w: ^Writer, key: string, value: f32) {
	buffer: [64]byte
	raw_member(w, key, format_number(buffer[:], value))
}

// Whole numbers bare, others in their shortest form that reads back the same.
@(private)
format_number :: proc(buffer: []byte, value: f32) -> string {
	if value == f32(i64(value)) && abs(value) < 1e9 {
		return strconv.write_int(buffer, i64(value), 10)
	}
	return strconv.write_float(buffer, f64(value), 'f', -1, 32, {})
}

@(private)
open_object :: proc(w: ^Writer, key: string) {
	if key != "" {
		key_line(w, key)
		strings.write_string(&w.b, w.newline)
	}
	start_line(w)
	strings.write_byte(&w.b, '{')
	strings.write_string(&w.b, w.newline)
	w.depth += 1
}

// Closes an object; in an array its comma follows.
@(private)
close_object :: proc(w: ^Writer, in_array: bool) {
	w.depth -= 1
	start_line(w)
	strings.write_string(&w.b, in_array ? "}," : "}")
	strings.write_string(&w.b, w.newline)
}

@(private)
open_array :: proc(w: ^Writer, key: string) {
	key_line(w, key)
	strings.write_string(&w.b, w.newline)
	start_line(w)
	strings.write_byte(&w.b, '[')
	strings.write_string(&w.b, w.newline)
	w.depth += 1
}

@(private)
close_array :: proc(w: ^Writer) {
	w.depth -= 1
	start_line(w)
	strings.write_byte(&w.b, ']')
	strings.write_string(&w.b, w.newline)
}

// An AnimFile node with ModelDoc's full field set, as humanoid-retargeter
// writes it; last_comma false leaves the comma after it to the text around.
@(private)
anim_file :: proc(w: ^Writer, a: Anim_Entry, root_bone: string, last_comma := true) {
	open_object(w, "")
	switch {
	case a.prefab != "":
		str_member(w, "_class", "Prefab")
		str_member(w, "target_file", a.prefab)
	case a.bind_pose:
		str_member(w, "_class", "AnimBindPose")
		str_member(w, "name", a.name)
		// As stock models write it (goatee.vmdl).
		str_member(w, "activity_name", "")
		number(w, "activity_weight", 1)
		str_member(w, "weight_list_name", "")
		number(w, "fade_in_time", 0.2)
		number(w, "fade_out_time", 0.2)
		boolean(w, "looping", false)
		boolean(w, "delta", false)
		boolean(w, "worldSpace", false)
		boolean(w, "hidden", false)
		boolean(w, "anim_markup_ordered", false)
		boolean(w, "disable_compression", false)
		boolean(w, "enable_scale", false)
		number(w, "frame_count", 1)
		number(w, "frame_rate", 30)
	case:
		str_member(w, "_class", "AnimFile")
		if a.note != "" {
			str_member(w, "note", a.note)
		}
		str_member(w, "name", a.name)
		anim_file_fields(w, a)
	}
	if last_comma {
		close_object(w, true)
		return
	}
	w.depth -= 1
	start_line(w)
	strings.write_byte(&w.b, '}')
}

@(private)
anim_file_fields :: proc(w: ^Writer, a: Anim_Entry) {
	if has_children(a) {
		open_array(w, "children")
		anim_children(w, a)
		close_array(w)
	}
	str_member(w, "activity_name", "")
	number(w, "activity_weight", 1)
	str_member(w, "weight_list_name", "")
	number(w, "fade_in_time", 0.2)
	number(w, "fade_out_time", 0.2)
	boolean(w, "looping", a.looping)
	boolean(w, "delta", a.delta)
	boolean(w, "worldSpace", false)
	boolean(w, "hidden", false)
	boolean(w, "anim_markup_ordered", false)
	boolean(w, "disable_compression", false)
	boolean(w, "disable_interpolation", false)
	boolean(w, "enable_scale", false)
	str_member(w, "source_filename", a.source)
	number(w, "start_frame", -1)
	number(w, "end_frame", -1)
	number(w, "framerate", -1)
	number(w, "take", 0)
	boolean(w, "reverse", false)
}

@(private = "file")
has_children :: proc(a: Anim_Entry) -> bool {
	return a.extract_motion.bone != "" || len(a.footsteps) > 0 || a.subtract != "" || len(a.add_layers) > 0
}

// An AnimFile's children, as stock clips list them: the delta's subtraction
// and layers, motion extraction, then a footstep event (AnimEvent) per foot
// coming down.
@(private = "file")
anim_children :: proc(w: ^Writer, a: Anim_Entry) {
	e := a.extract_motion
	if a.subtract != "" {
		open_object(w, "")
		str_member(w, "_class", "AnimSubtract")
		str_member(w, "anim_name", a.subtract)
		number(w, "frame", f32(a.subtract_frame))
		close_object(w, true)
	}
	for layer in a.add_layers {
		open_object(w, "")
		str_member(w, "_class", "AnimAddLayer")
		str_member(w, "anim_name", layer)
		close_object(w, true)
	}
	if e.bone != "" {
		open_object(w, "")
		str_member(w, "_class", "ExtractMotion")
		if a.note != "" {
			str_member(w, "note", a.note)
		}
		boolean(w, "extract_tx", e.tx)
		boolean(w, "extract_ty", e.ty)
		boolean(w, "extract_tz", e.tz)
		boolean(w, "extract_rz", e.rz)
		boolean(w, "linear", e.linear)
		boolean(w, "quadratic", false)
		str_member(w, "root_bone_name", e.bone)
		str_member(w, "motion_type", "Single")
		close_object(w, true)
	}
	for f in a.footsteps {
		footstep_node(w, f, a.note != "" ? a.note : OWN_EVENT_NOTE)
	}
}

@(private)
footstep_node :: proc(w: ^Writer, f: Footstep, note := "") {
	buffer: [32]byte
	open_object(w, "")
	str_member(w, "_class", "AnimEvent")
	if note != "" {
		str_member(w, "note", note)
	}
	str_member(w, "event_class", FOOTSTEP_EVENT)
	number(w, "event_frame", f32(int(f.frame + 0.5)))
	open_object(w, "event_keys")
	if f.attachment != "" {
		str_member(w, "Attachment", f.attachment)
	}
	// Stock models write the foot as a string.
	str_member(w, "Foot", strconv.write_int(buffer[:], i64(f.foot), 10))
	number(w, "Volume", f.volume)
	if f.leg != "" {
		str_member(w, "Leg", f.leg)
	}
	close_object(w, false)
	close_object(w, true)
}

// A ModelDoc document (a model or prefab) with every sequence it lists that is
// not a delta itself given the delta layer named layer (AnimAddLayer, Source's
// $addlayer: how the Source proportion trick layers proportions onto every
// animation), and each Prefab's target_file found in prefabs replaced by what
// it maps to. Every other byte stays. count says how many sequences got it.
layer_animations :: proc(text, layer: string, prefabs: map[string]string, allocator := context.allocator) -> (result: string, count: int, error: string) {
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return "", 0, parse_error
	}
	newline := strings.contains(text, "\r\n") ? "\r\n" : "\n"
	edits := make([dynamic]Edit, context.temp_allocator)
	node, _, found := member_of(root, "rootNode")
	if !found {
		return "", 0, "VMDL: no rootNode"
	}
	visit_layered(text, node, layer, prefabs, newline, &edits, &count)
	return apply(text, edits[:], allocator), count, ""
}

// The prefabs a document's lists pull in (target_file of each Prefab), in
// order; not those inside a sequence (its markup), which layer_animations
// leaves as they are.
prefab_files :: proc(text: string, allocator := context.allocator) -> (files: []string, error: string) {
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return nil, parse_error
	}
	out := make([dynamic]string, allocator)
	collect :: proc(v: kv3.Value, out: ^[dynamic]string) {
		switch kv3.get_string(v, "_class") {
		case "AnimFile":
			return
		case "Prefab":
			if f := kv3.get_string(v, "target_file"); f != "" {
				append(out, f)
			}
		}
		for item in kv3.get_array(v, "children") {
			collect(item, out)
		}
	}
	collect(kv3.get(root, "rootNode"), &out)
	return out[:], ""
}

@(private)
visit_layered :: proc(text: string, node: kv3.Value, layer: string, prefabs: map[string]string, newline: string, edits: ^[dynamic]Edit, count: ^int) {
	class := kv3.get_string(node, "_class")
	if class == "Prefab" {
		if to, ok := prefabs[kv3.get_string(node, "target_file")]; ok {
			_, member, _ := member_of(node, "target_file")
			if start, end, span_ok := kv3.member_span(text, member); span_ok {
				append(edits, Edit{start, end, strings.concatenate({`"`, to, `"`}, context.temp_allocator)})
			}
		}
		return
	}
	children, children_member, has_children := member_of(node, "children")
	if class == "AnimFile" && !kv3.get_bool(node, "delta") && !kv3.get_bool(node, "worldSpace") {
		is_delta := false
		for c in kv3.get_array(node, "children") {
			child := kv3.get_string(c, "_class")
			is_delta ||= child == "AnimSubtract" || child == "AnimSubtractModelSpace"
		}
		if !is_delta && !kv3.get_bool(node, "disabled") {
			add_layer_node(text, node, children_member, has_children, layer, newline, edits)
			count^ += 1
		}
		return
	}
	if items, ok := children.(kv3.Array); ok {
		for item in items {
			visit_layered(text, item, layer, prefabs, newline, edits, count)
		}
	}
}

// An AnimAddLayer at the end of an AnimFile's children, or a children list
// holding it after its _class line.
@(private)
add_layer_node :: proc(text: string, node: kv3.Value, children: kv3.Member, has_children: bool, layer, newline: string, edits: ^[dynamic]Edit) {
	_, class_member, _ := member_of(node, "_class")
	indent := line_indent(text, class_member.at)
	w := Writer {
		b       = strings.builder_make(context.temp_allocator),
		newline = newline,
	}
	if has_children {
		start, _, ok := kv3.member_span(text, children)
		if !ok {
			return
		}
		_, close, items_ok := kv3.item_spans(text, start, context.temp_allocator)
		if !items_ok {
			return
		}
		// Before the line the ']' is on, one level deeper than it.
		line := close
		for line > 0 && text[line - 1] != '\n' {
			line -= 1
		}
		w.indent = strings.concatenate({line_indent(text, close), "\t"}, context.temp_allocator)
		open_object(&w, "")
		str_member(&w, "_class", "AnimAddLayer")
		str_member(&w, "anim_name", layer)
		close_object(&w, true)
		append(edits, Edit{line, line, strings.to_string(w.b)})
		return
	}
	// After the _class line.
	at := class_member.at
	for at < len(text) && text[at] != '\n' {
		at += 1
	}
	at = min(at + 1, len(text))
	w.indent = indent
	open_array(&w, "children")
	open_object(&w, "")
	str_member(&w, "_class", "AnimAddLayer")
	str_member(&w, "anim_name", layer)
	close_object(&w, true)
	close_array(&w)
	append(edits, Edit{at, at, strings.to_string(w.b)})
}

// The text of a document's own AnimationList node, as it is written; "" when
// it has none.
animation_list_text :: proc(text: string) -> (list: string, error: string) {
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return "", parse_error
	}
	node, _, found := member_of(root, "rootNode")
	if !found {
		return "", "VMDL: no rootNode"
	}
	_, children_member, has_children := member_of(node, "children")
	if !has_children {
		return "", ""
	}
	start, _, ok := kv3.member_span(text, children_member)
	items, _, items_ok := kv3.item_spans(text, start, context.temp_allocator)
	if !ok || !items_ok {
		return "", "VMDL: its root's children cannot be located"
	}
	for item, i in kv3.get_array(node, "children") {
		if kv3.get_string(item, "_class") == "AnimationList" && i < len(items) {
			return text[items[i][0]:items[i][1]], ""
		}
	}
	return "", ""
}

// A prefab holding nodes (each a node's text, as written in a list) under a
// root, for a model to pull in with a Prefab node.
write_prefab :: proc(nodes: []string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, MODELDOC_HEADER)
	strings.write_string(&b, "\n{\n\trootNode = \n\t{\n\t\t_class = \"RootNode\"\n\t\tchildren = \n\t\t[\n\t\t\t")
	for n in nodes {
		strings.write_string(&b, n)
		strings.write_string(&b, ",\n\t\t\t")
	}
	strings.write_string(&b, "\n\t\t]\n\t\tmodel_archetype = \"\"\n\t\tprimary_associated_entity = \"\"\n\t\tanim_graph_name = \"\"\n\t\tbase_model_name = \"\"\n\t}\n}\n")
	return strings.to_string(b)
}

// A model's text with its root's string member key set to value; every other
// byte stays. The member must be there.
set_root_string :: proc(text, key, value: string, allocator := context.allocator) -> (result: string, error: string) {
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return "", parse_error
	}
	node, _, found := member_of(root, "rootNode")
	if !found {
		return "", "VMDL: no rootNode"
	}
	_, member, has := member_of(node, key)
	if !has {
		return "", strings.concatenate({"VMDL: its root has no ", key}, context.temp_allocator)
	}
	start, end, ok := kv3.member_span(text, member)
	if !ok {
		return "", strings.concatenate({"VMDL: its ", key, " cannot be located"}, context.temp_allocator)
	}
	edits := [1]Edit{{start, end, strings.concatenate({`"`, value, `"`}, context.temp_allocator)}}
	return apply(text, edits[:], allocator), ""
}
