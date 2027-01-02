// The Arm Retargeter (sbox-humanoid-hand-retargeter's editor pipeline): opens
// the first-person sources (an FBX's takes in view space, a weapon model's
// sequences in engine space) and the target arms, keeps reviewed mappings per
// rig, and bakes clips onto the target. arm_export.odin writes the results.
package usecases

import "core:crypto/sha2"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../domain"
import "../formats/fbx"
import "../formats/kv3"
import "../formats/model"
import "../formats/resource"
import "../formats/vmdl"

// The FPS arms the s&box install ships, as the library offers them: asset
// paths in its content addon.
ARM_HUMAN_ARMS :: "weapons/shared/first_person/v_first_person_arms_human.vmdl"
ARM_CITIZEN_ARMS :: "weapons/shared/first_person/v_first_person_arms_citizen.fbx"
@(private)
ARM_STOCK_CONTENT :: "addons/content/Assets/"
ARM_DEFAULT_OUTPUT :: "models/hand_retargeter/retargeted_hands.vmdl"

Arm_Graph_System :: enum u8 {
	None,
	Anim_Graph_1,
	Anim_Graph_2,
}

// How the library's dock names a graph system.
arm_graph_text :: proc(g: Arm_Graph_System) -> string {
	switch g {
	case .Anim_Graph_2:
		return "Using AnimGraph2"
	case .Anim_Graph_1:
		return "AnimGraph1 (legacy)"
	case .None:
	}
	return "No animation graph"
}

// A clip a source holds and where its full poses come from.
Arm_Clip_Info :: struct {
	name:     string,
	frames:   int,
	fps:      f32,
	looping:  bool,
	// The take or AnimFile in the source's retarget reading, or -1.
	index:    int,
	// A compiled sequence (a model without editable source), or -1.
	compiled: int,
	// An additive sequence as compiled: a delta on the bind pose.
	delta:    bool,
}

// A source of first-person animation.
Arm_Source :: struct {
	path:        string,
	// A weapon model (VMDL): its sequences are sampled in engine space.
	is_model:    bool,
	// Its s&box asset path, for a model.
	asset:       string,
	rig:         domain.Arm_Skeleton,
	axes:        domain.View_Axes,
	// The turn onto view space given to the roots of a file's rig and clips.
	turn:        quaternion128,
	turned:      bool,
	// Model-file units to centimetres.
	to_cm:       f32,
	mapping:     domain.Hand_Mapping,
	palms:       domain.Palm_Frames,
	clips:       []Arm_Clip_Info,
	graph:       Arm_Graph_System,
	// The graph file the weapon plays (absolute), "" for none.
	graph_file:  string,
	reading:     Retarget_Source,
	compiled:    resource.Model,
	has_compiled: bool,
	notes:       []string,
}

Arm_Target_Kind :: enum u8 {
	Model,
	Fbx,
}

// The arms to retarget onto.
Arm_Target :: struct {
	path:      string,
	kind:      Arm_Target_Kind,
	// Its s&box asset path, for a model.
	asset:     string,
	// As the compiled model has it: engine space, centimetres; for an FBX
	// after the fit its import will apply.
	rig:       domain.Arm_Skeleton,
	mapping:   domain.Hand_Mapping,
	palms:     domain.Palm_Frames,
	graph:     Arm_Graph_System,
	fit:       domain.Target_Fit,
	// An FBX target's reading (meshes, materials) for its import.
	reading:   Retarget_Source,
	// Per bone, the turn that brings an FBX target's arm bones to point
	// along X (empty when they do); the rig and the reading's skeleton are
	// in those frames, file_skeleton as the file has it (its takes' frames).
	turns:     []quaternion128,
	file_skeleton: model.Skeleton,
	// Hands an FBX target hung under IK controls, moved under their
	// forearms: the hand and the parent the file gives it (its takes'
	// frame for that hand).
	ik_hands:  [][2]int,
	notes:     []string,
}

// ---- skeletons --------------------------------------------------------------------

@(private)
arm_rig_of :: proc(skeleton: model.Skeleton, to_cm: f32, allocator := context.allocator) -> domain.Arm_Skeleton {
	scales := parent_scales(skeleton)
	bones := make([]domain.Arm_Bone, len(skeleton.bones), allocator)
	for b, i in skeleton.bones {
		bones[i] = {b.name, b.parent, {b.rest.translation * scales[i] * to_cm, domain.arm_normalize_q(b.rest.rotation)}}
	}
	return domain.arm_skeleton_from(bones, allocator)
}

// What each bone's translations are scaled by in a rig that carries no
// scale: its ancestors' scales multiplied. A Blender armature exported at
// 100 (Drillimpact's PSX arms) holds its bones in metres under it while its
// meshes are in centimetres.
@(private)
parent_scales :: proc(skeleton: model.Skeleton) -> [][3]f32 {
	out := make([][3]f32, len(skeleton.bones), context.temp_allocator)
	for b, i in skeleton.bones {
		out[i] = b.parent >= 0 ? out[b.parent] * skeleton.bones[b.parent].rest.scale : 1
	}
	return out
}

// Hangs each hand that hangs under an IK control (para's FPS arms:
// hand.R under hand.R.control, the arm chain ending at forearm.R) under its
// forearm, where it rests: the hand and the parent the file gave it. A
// forearm listed after its hand stays as it is (parents come first).
@(private)
arm_attach_ik_hands :: proc(skeleton: ^model.Skeleton) -> [][2]int {
	rig := arm_rig_of(domain.engine_space(skeleton^, context.temp_allocator), 1, context.temp_allocator)
	mapping := domain.detect_hands(rig, nil, context.temp_allocator)
	moved := make([dynamic][2]int)
	bones: []model.Bone
	worlds := make([]model.Transform, len(skeleton.bones), context.temp_allocator)
	model.rest_world(skeleton^, worlds)
	for h in mapping.hands {
		if h.forearm < 0 || h.forearm > h.wrist || domain.arm_descends(rig, h.wrist, h.forearm) {
			continue
		}
		if bones == nil {
			bones = slice.clone(skeleton.bones)
		}
		append(&moved, [2]int{h.wrist, bones[h.wrist].parent})
		bones[h.wrist].parent = h.forearm
		bones[h.wrist].rest = model.transform_mul(model.transform_inverse(worlds[h.forearm]), worlds[h.wrist])
	}
	if bones != nil {
		skeleton.bones = bones
	}
	return moved[:]
}

// A model's rig rested at its compiled bind, bone by bone where the compiled
// skeleton has the bone under the same parent. The owner model's skeleton is
// this rest, and s&box plays it against the compiled skeleton: wherever the
// reading's rest differs from that bind (a file saved mid-pose, as the MP5's
// bolt, stock and magazine are, 10-11 cm apart, before the reader rested
// clusters on their TransformLink) those parts would float off their bones.
arm_rest_at_compiled_bind :: proc(rig: domain.Arm_Skeleton, compiled: resource.Model, allocator := context.allocator) -> domain.Arm_Skeleton {
	bones := slice.clone(rig.bones, allocator)
	for &b in bones {
		for c in compiled.bones {
			if c.name != b.name {
				continue
			}
			parent := c.parent >= 0 ? compiled.bones[c.parent].name : ""
			own := b.parent >= 0 ? bones[b.parent].name : ""
			if parent == own {
				b.rest = {c.position * 2.54, domain.arm_normalize_q(c.rotation)}
			}
			break
		}
	}
	return domain.arm_skeleton_from(bones, allocator)
}

// A rig as a model skeleton in centimetres, Z up (for the DMX writers).
arm_model_skeleton :: proc(rig: domain.Arm_Skeleton, allocator := context.allocator) -> model.Skeleton {
	bones := make([]model.Bone, len(rig.bones), allocator)
	for b, i in rig.bones {
		bones[i] = {name = b.name, parent = b.parent, rest = {b.rest.pos, b.rest.rot, {1, 1, 1}}}
	}
	return {bones = bones, up_axis = .Z, unit_meters = 0.01, unit_stated = true}
}

@(private)
units_to_cm :: proc(skeleton: model.Skeleton) -> f32 {
	return skeleton.unit_meters > 0 ? skeleton.unit_meters * 100 : 1
}

// The turn ModelDoc gives a Y-up file's roots onto s&box's Z up.
@(private)
ENGINE_TURN :: quaternion128(quaternion(x = 0.5, y = 0.5, z = 0.5, w = 0.5))

// The s&box asset path of a file: what follows its Assets folder.
arm_asset_path :: proc(path: string, allocator := context.allocator) -> string {
	clean, _ := strings.replace_all(path, `\`, "/", context.temp_allocator)
	lower := strings.to_lower(clean, context.temp_allocator)
	if i := strings.last_index(lower, "/assets/"); i >= 0 {
		return strings.clone(clean[i + 8:], allocator)
	}
	return strings.clone(clean, allocator)
}

// ---- presets ---------------------------------------------------------------------------

// A rig's signature as the library keys its presets: SHA-256 over each bone's
// name, parent and rest (BinaryWriter's layout), lower-case hex.
arm_rig_signature :: proc(rig: domain.Arm_Skeleton, allocator := context.allocator) -> string {
	h: sha2.Context_256
	sha2.init_256(&h)
	for b in rig.bones {
		// A 7-bit encoded length, then the UTF-8 bytes.
		n := len(b.name)
		buffer: [5]byte
		k := 0
		for {
			c := byte(n & 0x7f)
			n >>= 7
			if n != 0 {
				c |= 0x80
			}
			buffer[k] = c
			k += 1
			if n == 0 {
				break
			}
		}
		sha2.update(&h, buffer[:k])
		sha2.update(&h, transmute([]byte)b.name)
		parent := i32(b.parent)
		sha2.update(&h, slice.bytes_from_ptr(&parent, 4))
		values := [7]f32{b.rest.pos.x, b.rest.pos.y, b.rest.pos.z, b.rest.rot.x, b.rest.rot.y, b.rest.rot.z, b.rest.rot.w}
		sha2.update(&h, slice.to_bytes(values[:]))
	}
	digest: [32]byte
	sha2.final(&h, digest[:])
	hex := "0123456789abcdef"
	out := make([]byte, 64, allocator)
	for v, i in digest {
		out[2 * i], out[2 * i + 1] = hex[v >> 4], hex[v & 15]
	}
	return string(out)
}

@(private)
arm_presets_folder :: proc(s: Services, allocator := context.allocator) -> string {
	folder := s.env.config_directory(context.temp_allocator)
	if folder == "" {
		return ""
	}
	return join({folder, "arm", "presets"}, allocator)
}

// The folders a rig's preset may be in: toolgun's, and the library's in a
// project (<project>/.sbox/hand-retargeter) when one is given.
@(private)
arm_preset_folders :: proc(s: Services, project: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	if f := arm_presets_folder(s, context.temp_allocator); f != "" {
		append(&out, f)
	}
	if project != "" {
		append(&out, join({project, ".sbox", "hand-retargeter"}, context.temp_allocator))
	}
	return out[:]
}

@(private)
json_int :: proc(v: json.Value) -> (int, bool) {
	#partial switch n in v {
	case json.Integer:
		return int(n), true
	case json.Float:
		return int(n), true
	}
	return -1, false
}

@(private)
json_index :: proc(v: json.Value) -> int {
	n, ok := json_int(v)
	return ok ? n : -1
}

@(private)
json_ints :: proc(v: json.Value) -> []int {
	a, _ := v.(json.Array)
	out := make([]int, len(a))
	for x, i in a {
		out[i] = json_index(x)
	}
	return out
}

// A preset's hands in the library's file (records with PascalCase names,
// enums as numbers, absent bones null), checked against the rig.
@(private)
parse_arm_preset :: proc(rig: domain.Arm_Skeleton, text: string) -> (hands: []domain.Hand_Rig, ok: bool) {
	value, err := json.parse_string(text, .JSON5, true)
	if err != nil {
		return
	}
	list, is_list := value.(json.Array)
	if !is_list {
		return
	}
	out := make([dynamic]domain.Hand_Rig)
	n := len(rig.bones)
	valid :: proc(n, i: int) -> bool {return i >= -1 && i < n}
	for item in list {
		o, is_object := item.(json.Object)
		if !is_object {
			return
		}
		side_value, has_side := json_int(o["Side"])
		if !has_side || side_value < 0 || side_value > 1 {
			return
		}
		h := domain.Hand_Rig {
			side      = domain.Hand_Side(side_value),
			wrist     = json_index(o["Wrist"]),
			clavicle  = json_index(o["Clavicle"]),
			upper_arm = json_index(o["UpperArm"]),
			forearm   = json_index(o["Forearm"]),
			helpers   = json_ints(o["Helpers"]),
		}
		digits := make([dynamic]domain.Digit_Chain)
		digit_list, _ := o["Digits"].(json.Array)
		for d in digit_list {
			dd, _ := d.(json.Object)
			role, has_role := json_int(dd["Role"])
			if !has_role || role < 0 || role > 5 {
				return
			}
			slot, _ := dd["ExtraSlot"].(json.String)
			append(&digits, domain.Digit_Chain{domain.Digit_Role(role), strings.clone(slot), json_ints(dd["Segments"]), json_index(dd["Metacarpal"]), json_index(dd["Tip"])})
		}
		h.digits = digits[:]
		if h.wrist < 0 || h.wrist >= n || !valid(n, h.clavicle) || !valid(n, h.upper_arm) || !valid(n, h.forearm) {
			return
		}
		append(&out, h)
	}
	return out[:], true
}

@(private)
read_arm_palms :: proc(text: string) -> (palms: domain.Palm_Frames, ok: bool) {
	value, err := json.parse_string(text, .JSON5, true)
	if err != nil {
		return
	}
	list, is_list := value.(json.Array)
	if !is_list {
		return
	}
	f :: proc(v: json.Value) -> f32 {
		#partial switch n in v {
		case json.Float:
			return f32(n)
		case json.Integer:
			return f32(n)
		}
		return math.nan_f32()
	}
	for item in list {
		o, _ := item.(json.Object)
		side, has := json_int(o["Side"])
		if !has || side < 0 || side > 1 {
			return {}, false
		}
		q := domain.arm_q(f(o["X"]), f(o["Y"]), f(o["Z"]), f(o["W"]))
		l := q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w
		if !domain.arm_finite(l) || l < 1e-8 {
			return {}, false
		}
		palms[domain.Hand_Side(side)] = domain.arm_normalize_q(q)
	}
	return palms, true
}

// A rig's saved mapping, upgraded as the library upgrades presets that
// confirmed five numbered rays as extras when detection now names them; nil
// when there is none or it no longer validates.
arm_preset_load :: proc(s: Services, rig: domain.Arm_Skeleton, project := "", allocator := context.allocator) -> (mapping: domain.Hand_Mapping, palms: domain.Palm_Frames, found: bool) {
	context.allocator = allocator
	signature := arm_rig_signature(rig, context.temp_allocator)
	for folder in arm_preset_folders(s, project) {
		path := join({folder, strings.concatenate({signature, ".json"}, context.temp_allocator)}, context.temp_allocator)
		data, ok := s.files.read_file(path, context.temp_allocator)
		if !ok {
			continue
		}
		hands, parsed := parse_arm_preset(rig, string(data))
		if !parsed {
			continue
		}
		has_palms := false
		if palm_data, has := s.files.read_file(strings.concatenate({path, ".palms.json"}, context.temp_allocator), context.temp_allocator); has {
			palms, has_palms = read_arm_palms(string(palm_data))
			if !has_palms {
				palms = {}
			}
		}
		mapping = domain.detect_hands(rig, hands)
		automatic := domain.detect_hands(rig, nil, context.temp_allocator)
		any_palm := false
		for side in domain.Hand_Side {
			_, given := palms[side].?
			any_palm ||= given
		}
		if !automatic.needs_review && !any_palm {
			upgraded := make([]domain.Hand_Rig, len(mapping.hands))
			for hand, i in mapping.hands {
				upgraded[i] = hand
				detected, has := domain.Hand_Rig{}, false
				for a in automatic.hands {
					if a.side == hand.side && a.wrist == hand.wrist {
						detected, has = a, true
					}
				}
				all_extra := len(hand.digits) == 5
				for d in hand.digits {
					all_extra &&= d.role == .Extra
				}
				if !all_extra || !has {
					continue
				}
				roles: bit_set[domain.Digit_Role]
				any_extra := false
				for d in detected.digits {
					roles += {d.role}
					any_extra ||= d.role == .Extra
				}
				if card(roles) != 5 || any_extra {
					continue
				}
				same := true
				for d in hand.digits {
					matched := false
					for a in detected.digits {
						matched ||= slice.equal(domain.digit_bones(a), domain.digit_bones(d))
					}
					same &&= matched
				}
				if same {
					upgraded[i] = detected
				}
			}
			mapping = domain.detect_hands(rig, upgraded)
		}
		if mapping.needs_review {
			continue
		}
		return mapping, palms, true
	}
	return {}, {}, false
}

// Saves a confirmed mapping (and palm frames) for every rig with this
// signature, in the library's format; the file written, or why not.
arm_preset_save :: proc(s: Services, rig: domain.Arm_Skeleton, mapping: domain.Hand_Mapping, palms: domain.Palm_Frames) -> (path: string, error: string) {
	if mapping.needs_review {
		return "", "Confirm a valid mapping before saving it."
	}
	folder := arm_presets_folder(s, context.temp_allocator)
	if folder == "" || !s.files.make_directory(folder) {
		return "", "toolgun has no config folder to keep presets in"
	}
	b := strings.builder_make(context.temp_allocator)
	nullable :: proc(b: ^strings.Builder, v: int) {
		if v < 0 {
			strings.write_string(b, "null")
		} else {
			fmt.sbprint(b, v)
		}
	}
	ints :: proc(b: ^strings.Builder, values: []int) {
		strings.write_byte(b, '[')
		for v, i in values {
			if i > 0 {
				strings.write_string(b, ", ")
			}
			fmt.sbprint(b, v)
		}
		strings.write_byte(b, ']')
	}
	strings.write_string(&b, "[")
	for h, i in mapping.hands {
		strings.write_string(&b, i > 0 ? ",\n  {\n" : "\n  {\n")
		fmt.sbprintf(&b, "    \"Side\": %d,\n    \"Wrist\": %d,\n    \"Clavicle\": ", int(h.side), h.wrist)
		nullable(&b, h.clavicle)
		strings.write_string(&b, ",\n    \"UpperArm\": ")
		nullable(&b, h.upper_arm)
		strings.write_string(&b, ",\n    \"Forearm\": ")
		nullable(&b, h.forearm)
		strings.write_string(&b, ",\n    \"Digits\": [")
		for d, k in h.digits {
			strings.write_string(&b, k > 0 ? ",\n      {\n" : "\n      {\n")
			fmt.sbprintf(&b, "        \"Role\": %d,\n        \"Segments\": ", int(d.role))
			ints(&b, d.segments)
			strings.write_string(&b, ",\n        \"Metacarpal\": ")
			nullable(&b, d.metacarpal)
			strings.write_string(&b, ",\n        \"Tip\": ")
			nullable(&b, d.tip)
			strings.write_string(&b, ",\n        \"ExtraSlot\": ")
			json_quote(&b, d.extra_slot)
			strings.write_string(&b, "\n      }")
		}
		strings.write_string(&b, len(h.digits) > 0 ? "\n    ],\n    \"Helpers\": " : "],\n    \"Helpers\": ")
		ints(&b, h.helpers)
		strings.write_string(&b, "\n  }")
	}
	strings.write_string(&b, len(mapping.hands) > 0 ? "\n]" : "]")
	signature := arm_rig_signature(rig, context.temp_allocator)
	path = join({folder, strings.concatenate({signature, ".json"}, context.temp_allocator)})
	if !s.files.write_file(path, transmute([]byte)strings.to_string(b)) {
		return "", fmt.aprintf("cannot write %s", path)
	}
	p := strings.builder_make(context.temp_allocator)
	strings.write_byte(&p, '[')
	first := true
	for side in domain.Hand_Side {
		q, given := palms[side].?
		if !given {
			continue
		}
		fmt.sbprintf(&p, "%s{{\"Side\":%d,\"X\":%v,\"Y\":%v,\"Z\":%v,\"W\":%v}}", first ? "" : ",", int(side), q.x, q.y, q.z, q.w)
		first = false
	}
	strings.write_byte(&p, ']')
	if !s.files.write_file(strings.concatenate({path, ".palms.json"}, context.temp_allocator), transmute([]byte)strings.to_string(p)) {
		return "", fmt.aprintf("cannot write %s.palms.json", path)
	}
	return path, ""
}

@(private)
json_quote :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for c in s {
		switch c {
		case '"':
			strings.write_string(b, `\"`)
		case '\\':
			strings.write_string(b, `\\`)
		case '\n':
			strings.write_string(b, `\n`)
		case:
			strings.write_rune(b, c)
		}
	}
	strings.write_byte(b, '"')
}

// ---- opening sources -----------------------------------------------------------------

// The mapping a rig starts with: its saved preset, else detection.
@(private)
arm_mapping_for :: proc(s: Services, rig: domain.Arm_Skeleton, project: string) -> (domain.Hand_Mapping, domain.Palm_Frames, bool) {
	if m, palms, found := arm_preset_load(s, rig, project); found {
		return m, palms, true
	}
	return domain.detect_hands(rig), {}, false
}

// The project folder an Assets path lies in, "" for none.
arm_project_of :: proc(path: string) -> string {
	if assets, _, ok := smartport_asset_path(path, context.temp_allocator); ok {
		return filepath.dir(assets)
	}
	return ""
}

// Opens a source: an FBX (or any rig file toolgun reads) turned into view
// space, X forward and Z up; or a weapon model (VMDL) in engine space whose
// sequences are its AnimFiles' takes and its AnimGraph2 graph's clips (a
// compiled model's own sequences when it has no editable source). graph names
// the graph the weapon plays when its model does not (a prefab assigns it).
arm_open_source :: proc(s: Services, path: string, engine_path := "", graph := "", project := "", allocator := context.allocator) -> (source: Arm_Source, error: string) {
	context.allocator = allocator
	source.path = path
	source.turn = 1
	notes := make([dynamic]string)
	lower := strings.to_lower(path, context.temp_allocator)
	if strings.has_suffix(lower, ".vmdl") || strings.has_suffix(lower, ".vmdl_c") {
		error = open_arm_model_source(s, &source, engine_path, graph, &notes)
		source.notes = notes[:]
		if error == "" {
			source.mapping, source.palms, _ = arm_mapping_for(s, source.rig, project)
		}
		return
	}
	reading: Retarget_Source
	if reading, error = retarget_open(s, path, context.allocator, engine_path, images = false); error != "" {
		return
	}
	source.reading = reading
	append(&notes, ..reading.notes)
	source.to_cm = units_to_cm(reading.skeleton)
	native := arm_rig_of(reading.skeleton, source.to_cm)
	axes := domain.View_Axes{1, 1, 2, 1}
	switch reading.skeleton.up_axis {
	case .Z:
		axes.up = 2
	case .X:
		axes.up = 0
	case .Y:
	}
	if strings.has_suffix(lower, ".fbx") {
		if data, ok := s.files.read_file(path, context.temp_allocator); ok {
			if a, axes_error := fbx.read_axes(data); axes_error == "" {
				axes = {a.up, a.up_sign, a.front, a.front_sign}
			}
		}
	}
	native_map, native_palms, native_preset := arm_mapping_for(s, native, project)
	rig := native
	source.turn, source.turned = domain.to_view_axes(&rig, nil, axes, native_map)
	source.rig = rig
	source.axes = source.turned ? domain.View_Axes{2, 1, 0, 1} : axes
	if m, palms, found := arm_preset_load(s, rig, project); found {
		source.mapping, source.palms = m, palms
	} else if native_preset {
		// Mappings are by bone index; palm frames turn with the rig.
		source.mapping = native_map
		for side in domain.Hand_Side {
			if q, given := native_palms[side].?; given {
				source.palms[side] = domain.arm_normalize_q(source.turn * q)
			}
		}
	} else {
		source.mapping = domain.detect_hands(rig)
	}
	clips := make([]Arm_Clip_Info, len(reading.clips))
	for c, i in reading.clips {
		clips[i] = {name = c.name, frames = c.frames, fps = c.fps, index = i, compiled = -1}
	}
	source.clips = clips
	source.notes = notes[:]
	return
}

@(private)
open_arm_model_source :: proc(s: Services, source: ^Arm_Source, engine_path, graph: string, notes: ^[dynamic]string) -> (error: string) {
	path := source.path
	if strings.has_suffix(strings.to_lower(path, context.temp_allocator), "_c") {
		path = path[:len(path) - 2]
	}
	source.path = path
	source.is_model = true
	source.asset = arm_asset_path(path)
	source.axes = {2, 1, 0, 1}
	compiled := strings.concatenate({path, "_c"}, context.temp_allocator)
	if s.files.kind(compiled) == .File {
		if data, ok := s.files.read_file(compiled, context.allocator); ok {
			if m, model_error := resource.read_model(data); model_error == "" {
				source.compiled, source.has_compiled = m, true
			} else {
				append(notes, fmt.aprintf("%s: %s", filepath.base(compiled), model_error))
			}
		}
	}
	if s.files.kind(path) == .File {
		reading, open_error := retarget_open(s, path, context.allocator, engine_path, images = false)
		if open_error != "" {
			return open_error
		}
		source.reading = reading
		append(notes, ..reading.notes)
		// The model's bones as it compiles: its meshes' turned onto Z up.
		source.to_cm = units_to_cm(reading.skeleton)
		source.rig = arm_rig_of(domain.engine_space(reading.skeleton, context.allocator), source.to_cm)
		if source.has_compiled {
			source.rig = arm_rest_at_compiled_bind(source.rig, source.compiled)
		}
		clips := make([dynamic]Arm_Clip_Info)
		doc_animations := arm_vmdl_animations(s, reading, path)
		for c, i in reading.clips {
			info := Arm_Clip_Info{name = c.name, frames = c.frames, fps = c.fps, index = i, compiled = -1}
			if i < len(doc_animations) {
				info.looping = doc_animations[i].looping
			}
			append(&clips, info)
		}
		source.clips = clips[:]
	} else if source.has_compiled {
		append(notes, fmt.aprintf("%s has no editable source; its compiled sequences are used, additive ones as deltas on its bind pose", filepath.base(path)))
		// Its meshes, for the preview and the fingers' contact with the weapon.
		if reading, mesh_error := arm_compiled_reading(source.compiled); mesh_error == "" {
			source.reading = reading
		} else {
			append(notes, fmt.aprintf("%s: %s", filepath.base(compiled), mesh_error))
		}
		source.to_cm = 2.54
		bones := make([]domain.Arm_Bone, len(source.compiled.bones))
		for b, i in source.compiled.bones {
			bones[i] = {b.name, b.parent, {b.position * 2.54, domain.arm_normalize_q(b.rotation)}}
		}
		source.rig = domain.arm_skeleton_from(bones)
		clips := make([]Arm_Clip_Info, len(source.compiled.animations))
		for a, i in source.compiled.animations {
			clips[i] = {name = a.name, frames = a.frames, fps = a.fps, looping = a.looping, index = -1, compiled = i, delta = a.delta}
		}
		source.clips = clips
	} else {
		return fmt.aprintf("cannot read %s", path)
	}
	// The graph the weapon plays: the one given, its model's, or an
	// AnimGraph2 graph beside it naming it.
	source.graph_file = graph
	if graph == "" && source.reading.path != "" {
		text, ok := s.files.read_file(path, context.temp_allocator)
		if ok {
			root, _ := kv3.parse(string(text), context.temp_allocator)
			node := kv3.get(root, "rootNode")
			if g := kv3.get_string(node, "animation_graph_name"); g != "" {
				source.graph_file = resolve(s, source.reading.roots, g)
			} else if g = kv3.get_string(node, "anim_graph_name"); g != "" {
				source.graph_file = resolve(s, source.reading.roots, g)
			}
		}
	}
	switch {
	case source.graph_file == "":
		source.graph = .None
	case strings.has_suffix(strings.to_lower(source.graph_file, context.temp_allocator), ".ag"):
		source.graph = .Anim_Graph_2
	case:
		source.graph = .Anim_Graph_1
	}
	return ""
}

// The AnimFiles of a model in the order its reading lists them.
@(private)
arm_vmdl_animations :: proc(s: Services, reading: Retarget_Source, path: string) -> []vmdl.Animation {
	data, ok := s.files.read_file(path, context.temp_allocator)
	if !ok {
		return nil
	}
	content := Content{s, reading.roots}
	doc, doc_error := vmdl.read(string(data), {load_prefab, &content}, context.temp_allocator)
	if doc_error != "" {
		return nil
	}
	out := make([dynamic]vmdl.Animation, context.temp_allocator)
	for a in doc.animations {
		if a.source != "" {
			append(&out, a)
		}
	}
	return out[:]
}

// A clip's full poses on the source's rig in centimetres, at fps (its own
// rate when fps is 0), view space for a file, engine space for a model. A
// compiled additive sequence comes back as its delta applied to the bind.
arm_load_clip :: proc(s: Services, source: Arm_Source, index: int, fps: f32 = 0, allocator := context.allocator) -> (clip: domain.Arm_Clip, error: string) {
	context.allocator = allocator
	if index < 0 || index >= len(source.clips) {
		return {}, "no such clip"
	}
	info := source.clips[index]
	n := len(source.rig.bones)
	raw: model.Clip
	if info.compiled >= 0 {
		m := source.compiled
		a := m.animations[info.compiled]
		frame := resource.frame_make(m.bones, len(m.flex), context.temp_allocator)
		raw = {name = a.name, fps = a.fps, frames = max(a.frames, 0), bone_count = n}
		raw.translations = make([][3]f32, raw.frames * n, context.temp_allocator)
		raw.rotations = make([]quaternion128, raw.frames * n, context.temp_allocator)
		raw.scales = make([][3]f32, raw.frames * n, context.temp_allocator)
		for f in 0 ..< raw.frames {
			resource.frame_clear(&frame, m.bones)
			resource.decode_frame(a, f, &frame)
			for b in 0 ..< n {
				p := frame.positions[b] * 2.54
				q := domain.arm_normalize_q(frame.rotations[b])
				if a.delta {
					// A delta on the bind: rest rotation times the delta's.
					rest := source.rig.bones[b].rest
					p = rest.pos + p
					q = domain.arm_normalize_q(rest.rot * q)
				}
				raw.translations[f * n + b] = p
				raw.rotations[f * n + b] = q
				raw.scales[f * n + b] = {1, 1, 1}
			}
		}
	} else {
		reading := source.reading
		if source.is_model && info.index < len(reading.clip_sources) {
			// A model plays its AnimFiles' own local translations (the MP5's
			// clips carry its shoulders away from the mesh's bind), as the
			// library samples it through the engine.
			sources := slice.clone(reading.clip_sources, context.temp_allocator)
			sources[info.index].absolute = true
			reading.clip_sources = sources
		}
		loaded, load_error := retarget_load_clip(s, reading, info.index, context.temp_allocator)
		if load_error != "" {
			return {}, load_error
		}
		raw = loaded
		scales := parent_scales(reading.skeleton)
		for &t, k in raw.translations {
			t *= scales[k % raw.bone_count] * source.to_cm
		}
		if source.is_model && source.reading.skeleton.up_axis == .Y {
			turn_clip_roots(&raw, source.rig, ENGINE_TURN)
		}
		if source.turned {
			turn_clip_roots(&raw, source.rig, source.turn)
		}
	}
	rate := fps > 0 ? fps : (raw.fps > 0 ? raw.fps : 30)
	frames := raw.frames
	if fps > 0 && raw.fps > 0 && abs(raw.fps - fps) > 1e-3 {
		duration := f32(max(raw.frames - 1, 0)) / raw.fps
		frames = max(1, int(math.round(duration * fps)) + 1)
	}
	clip = {
		name    = strings.clone(info.name),
		fps     = rate,
		looping = info.looping,
		frames  = frames,
		locals  = make([]domain.Arm_XForm, frames * n),
	}
	pose := make([]model.Transform, n, context.temp_allocator)
	for f in 0 ..< frames {
		if frames == raw.frames {
			for b in 0 ..< n {
				clip.locals[f * n + b] = {raw.translations[f * n + b], domain.arm_normalize_q(raw.rotations[f * n + b])}
			}
			continue
		}
		model.clip_pose(raw, f32(f) / rate, pose)
		for b in 0 ..< n {
			clip.locals[f * n + b] = {pose[b].translation, domain.arm_normalize_q(pose[b].rotation)}
		}
	}
	return clip, ""
}

@(private)
turn_clip_roots :: proc(clip: ^model.Clip, rig: domain.Arm_Skeleton, turn: quaternion128) {
	n := clip.bone_count
	for f in 0 ..< clip.frames {
		for b, i in rig.bones {
			if b.parent >= 0 || i >= n {
				continue
			}
			clip.translations[f * n + i] = domain.arm_rotate(turn, clip.translations[f * n + i])
			clip.rotations[f * n + i] = domain.arm_normalize_q(turn * clip.rotations[f * n + i])
		}
	}
}

// ---- opening targets ----------------------------------------------------------------------

// A model's compiled file (its path with _c, whatever the disk's case),
// decoded; found is false when it has none.
@(private)
arm_compiled_model :: proc(s: Services, path: string, allocator := context.allocator) -> (m: resource.Model, found: bool, error: string) {
	compiled: string
	{
		context.allocator = context.temp_allocator
		compiled = resolve(s, {filepath.dir(path)}, strings.concatenate({filepath.base(path), "_c"}))
	}
	if compiled == "" {
		return
	}
	data, ok := s.files.read_file(compiled, allocator)
	if !ok {
		return {}, true, fmt.aprintf("cannot read %s", compiled, allocator = allocator)
	}
	model_error: string
	if m, model_error = resource.read_model(data, allocator); model_error != "" {
		return {}, true, fmt.aprintf("%s: %s", compiled, model_error, allocator = allocator)
	}
	return m, true, ""
}

// A compiled model as a reading: its skeleton and the meshes its default
// body groups show, in engine space and inches. What a model without its
// source (a Steam install's stock arms and weapons) is drawn from and what
// fingers are kept out of.
@(private)
arm_compiled_reading :: proc(m: resource.Model, allocator := context.allocator) -> (reading: Retarget_Source, error: string) {
	context.allocator = allocator
	compiled, mesh_error := resource.read_meshes(m)
	if mesh_error != "" {
		return {}, mesh_error
	}
	reading.kind = .VMDL
	reading.model_scale = 1
	reading.skeleton = smartport_compiled_skeleton(m)
	meshes := make([dynamic]domain.Mesh, 0, len(compiled))
	materials := make([dynamic]domain.Material)
	for c in compiled {
		if !resource.mesh_shown(c, m.default_groups) {
			continue
		}
		parts := make([]model.Mesh_Part, len(c.parts))
		for p, i in c.parts {
			index := -1
			for known, k in materials {
				if known.name == p.material {
					index = k
					break
				}
			}
			if index < 0 {
				index = len(materials)
				append(&materials, domain.Material{name = p.material, base_color = {1, 1, 1, 1}, texture = -1})
			}
			parts[i] = {p.first, p.count, index}
		}
		append(&meshes, domain.Mesh{name = c.name, positions = c.positions, joints = c.joints, weights = c.weights, indices = c.indices, parts = parts})
	}
	joined_normals(meshes[:])
	reading.meshes = meshes[:]
	reading.materials = materials[:]
	return reading, ""
}

// Gives meshes normals that go on over their seams: a compiled model has a
// vertex once for every texture island and part it is on. Edges stay hard.
joined_normals :: proc(meshes: []domain.Mesh, allocator := context.allocator) {
	EDGE :: 0.5
	// Parts that meet are not cut at the very same numbers.
	NEAR :: 0.001
	CELL :: 0.05
	Corner :: struct {
		mesh, vertex: int,
	}
	cell_of :: proc(p: [3]f32) -> [3]i32 {
		return {i32(math.floor(p.x / CELL)), i32(math.floor(p.y / CELL)), i32(math.floor(p.z / CELL))}
	}
	corners := make(map[[3]i32][dynamic]Corner, context.temp_allocator)
	split := make([][][3]f32, len(meshes), context.temp_allocator)
	for &mesh, m in meshes {
		split[m] = make([][3]f32, len(mesh.positions), context.temp_allocator)
		for i := 0; i + 2 < len(mesh.indices); i += 3 {
			a, b, c := mesh.indices[i], mesh.indices[i + 1], mesh.indices[i + 2]
			if int(max(a, b, c)) >= len(mesh.positions) {
				continue
			}
			n := linalg.cross(mesh.positions[b] - mesh.positions[a], mesh.positions[c] - mesh.positions[a])
			split[m][a] += n
			split[m][b] += n
			split[m][c] += n
		}
		for position, v in mesh.positions {
			cell := cell_of(position)
			list := corners[cell]
			if list == nil {
				list = make([dynamic]Corner, context.temp_allocator)
			}
			append(&list, Corner{m, v})
			corners[cell] = list
		}
	}
	for &mesh, m in meshes {
		mesh.normals = make([][3]f32, len(mesh.positions), allocator)
		for position, v in mesh.positions {
			own := linalg.normalize0(split[m][v])
			sum: [3]f32
			// Its own cell, and the ones it is right beside.
			lo, hi := cell_of(position - NEAR), cell_of(position + NEAR)
			for x in lo.x ..= hi.x {
				for y in lo.y ..= hi.y {
					for z in lo.z ..= hi.z {
						for corner in corners[{x, y, z}] {
							apart := meshes[corner.mesh].positions[corner.vertex] - position
							other := split[corner.mesh][corner.vertex]
							if linalg.length2(apart) <= NEAR * NEAR && linalg.dot(linalg.normalize0(other), own) >= EDGE {
								sum += other
							}
						}
					}
				}
			}
			mesh.normals[v] = linalg.normalize0(sum)
		}
	}
}

// A file's skeleton and meshes for the preview. A model's are its source's
// as the retargeter reads it, else its compiled model's: a Steam install
// ships its stock arms and weapons compiled only.
arm_model_reading :: proc(s: Services, path: string, engine_path := "", allocator := context.allocator) -> (reading: Retarget_Source, error: string) {
	lower := strings.to_lower(path, context.temp_allocator)
	compiled := strings.has_suffix(lower, ".vmdl_c")
	p := compiled ? path[:len(path) - 2] : path
	if s.files.kind(p) == .File || !(compiled || strings.has_suffix(lower, ".vmdl")) {
		return retarget_open(s, p, allocator, engine_path, images = false)
	}
	m, found, model_error := arm_compiled_model(s, p, allocator)
	if model_error != "" {
		return {}, model_error
	}
	if !found {
		return {}, fmt.aprintf("cannot read %s", p, allocator = allocator)
	}
	return arm_compiled_reading(m, allocator)
}

// A model as the engine has it: its bones as they are called and stand there,
// which its source's need not. found is false when it is not compiled.
compiled_model_reading :: proc(s: Services, path: string, allocator := context.allocator) -> (reading: Retarget_Source, found: bool, error: string) {
	m: resource.Model
	if m, found, error = arm_compiled_model(s, path, allocator); !found || error != "" {
		return
	}
	reading, error = arm_compiled_reading(m, allocator)
	return
}

// Opens the arms to retarget onto: a model (its compiled skeleton, else its
// meshes' turned onto Z up) or an FBX of custom hands, read as its import will
// compile it (Z up, centimetres, fitted to FPS proportions and facing).
arm_open_target :: proc(s: Services, path: string, engine_path := "", project := "", allocator := context.allocator) -> (target: Arm_Target, error: string) {
	context.allocator = allocator
	target.path = path
	notes := make([dynamic]string)
	lower := strings.to_lower(path, context.temp_allocator)
	if strings.has_suffix(lower, ".vmdl") || strings.has_suffix(lower, ".vmdl_c") {
		p := strings.has_suffix(lower, "_c") ? path[:len(path) - 2] : path
		target.path = p
		target.kind = .Model
		target.asset = arm_asset_path(p)
		compiled, has_compiled, compiled_error := arm_compiled_model(s, p)
		if compiled_error != "" {
			return {}, compiled_error
		}
		skeleton: model.Skeleton
		if has_compiled {
			skeleton = smartport_compiled_skeleton(compiled)
		} else if skeleton, error = smartport_mesh_skeleton(s, p, engine_path); error != "" {
			return
		}
		target.rig = arm_rig_of(skeleton, units_to_cm(skeleton))
		if text, ok := s.files.read_file(p, context.temp_allocator); ok {
			root, _ := kv3.parse(string(text), context.temp_allocator)
			node := kv3.get(root, "rootNode")
			switch {
			case kv3.get_string(node, "animation_graph_name") != "":
				target.graph = .Anim_Graph_2
			case kv3.get_string(node, "anim_graph_name") != "":
				target.graph = .Anim_Graph_1
			}
		} else if has_compiled {
			// No source (a Steam install's stock model): as compiled.
			if graph, graph2 := resource.model_graph(&compiled); graph != "" {
				target.graph = graph2 ? .Anim_Graph_2 : .Anim_Graph_1
			}
		}
	} else {
		target.kind = .Fbx
		reading: Retarget_Source
		if reading, error = retarget_open(s, path, context.allocator, engine_path); error != "" {
			return
		}
		if len(reading.meshes) == 0 {
			return {}, fmt.aprintf("%s has no skinned mesh to use as hands", filepath.base(path))
		}
		target.reading = reading
		append(&notes, ..reading.notes)
		target.ik_hands = arm_attach_ik_hands(&target.reading.skeleton)
		if len(target.ik_hands) > 0 {
			append(&notes, "Moved the hands from their IK controls under their forearms, as the arms deform, so a weapon graph's IK bends the arm to the hand.")
		}
		reading = target.reading
		engine := domain.engine_space(reading.skeleton)
		rig := arm_rig_of(engine, units_to_cm(reading.skeleton))
		fit := domain.fit_target(rig, domain.detect_hands(rig, nil, context.temp_allocator))
		target.fit = fit
		if fit.scale != 1 || fit.turn_around {
			bones := make([]domain.Arm_Bone, len(rig.bones))
			for b, i in rig.bones {
				bones[i] = b
				bones[i].rest.pos *= fit.scale
				if b.parent < 0 && fit.turn_around {
					bones[i].rest.pos = {-bones[i].rest.pos.x, -bones[i].rest.pos.y, bones[i].rest.pos.z}
					bones[i].rest.rot = domain.arm_normalize_q(domain.arm_axis_angle({0, 0, 1}, math.PI) * b.rest.rot)
				}
			}
			rig = domain.arm_skeleton_from(bones)
		}
		if fit.scale != 1 {
			append(&notes, fmt.aprintf("Applied FPS import scale %v to the mesh and all embedded animations to correct the oversized or undersized export.", fit.scale))
		}
		if fit.turn_around {
			append(&notes, "Turned the imported target 180 degrees to align its left and right shoulders with FPS weapon coordinates.")
		}
		target.rig = rig
	}
	target.mapping, target.palms, _ = arm_mapping_for(s, target.rig, project)
	if target.kind == .Fbx {
		if turns, any := domain.arm_x_turns(target.rig, target.mapping); any {
			target.turns = turns
			target.rig = domain.arm_turned_rig(target.rig, turns)
			target.file_skeleton = target.reading.skeleton
			target.reading.skeleton.bones = slice.clone(target.reading.skeleton.bones)
			for &b, i in target.reading.skeleton.bones {
				into: quaternion128 = b.parent >= 0 ? domain.arm_conj(turns[b.parent]) : 1
				b.rest.translation = domain.arm_rotate(into, b.rest.translation)
				b.rest.rotation = domain.arm_normalize_q(into * b.rest.rotation * turns[i])
			}
			// A mapping saved for the turned rig.
			if m, palms, found := arm_preset_load(s, target.rig, project); found {
				target.mapping, target.palms = m, palms
			}
			append(&notes, "Turned the upper arms and forearms to point along X, as s&box's FPS arms do, so a weapon graph's IK bends them without twisting.")
		}
	}
	target.notes = notes[:]
	return
}

// The FPS arms an install ships, as files ("" for one it lacks), for one it
// lacks why, in a sentence naming the file looked for, and the folder they
// were looked for in.
Arm_Stock :: struct {
	human, citizen:                 string,
	human_missing, citizen_missing: string,
	folder:                         string,
}

// The install's FPS arms: Human, a model (its source, or in an install that
// ships compiled content only, as Steam's does on Linux, its compiled model)
// and Citizen, an FBX the arms are imported from, which such an install
// leaves out.
arm_stock_targets :: proc(s: Services, engine_path: string, allocator := context.allocator) -> (stock: Arm_Stock) {
	if engine_path == "" {
		stock.human_missing = "No s&box install is known to take the Human FPS arms from."
		stock.citizen_missing = "No s&box install is known to take the Citizen FPS arms from."
		return
	}
	// As any s&box path: whatever the disk's case and separators.
	context.allocator = allocator
	roots := []string{engine_path}
	human :: ARM_STOCK_CONTENT + ARM_HUMAN_ARMS
	citizen :: ARM_STOCK_CONTENT + ARM_CITIZEN_ARMS
	folder := filepath.dir(ARM_HUMAN_ARMS)
	stock.folder = join({engine_path, filepath.dir(human)})
	compiled_only := false
	if stock.human = resolve(s, roots, human); stock.human == "" {
		stock.human = resolve(s, roots, human + "_c")
		compiled_only = stock.human != ""
	}
	if stock.human == "" {
		stock.human_missing = fmt.aprintf("The s&box install has no Human FPS arms: neither %s_c nor its source .vmdl is in %s of its content addon.", filepath.base(human), folder)
	}
	stock.citizen = resolve(s, roots, citizen)
	switch {
	case stock.citizen != "":
	case compiled_only:
		stock.citizen_missing = fmt.aprintf("This s&box install ships no Citizen FPS arms: it has compiled models only, and the Citizen arms are the source file %s (%s of the content addon).", filepath.base(citizen), folder)
	case:
		stock.citizen_missing = fmt.aprintf("The s&box install has no Citizen FPS arms: %s is not in %s of its content addon.", filepath.base(citizen), folder)
	}
	return
}

// ---- mappings by name (the JSON API's) ------------------------------------------------------

// A hand named by bones, as the library's request schema gives it.
Arm_Named_Digit :: struct {
	role:       domain.Digit_Role,
	segments:   []string,
	metacarpal: string,
	tip:        string,
	extra_slot: string,
}

Arm_Named_Hand :: struct {
	side:      domain.Hand_Side,
	wrist:     string,
	upper_arm: string,
	forearm:   string,
	clavicle:  string,
	helpers:   []string,
	digits:    []Arm_Named_Digit,
}

// A mapping from bones named in a request; detection runs on it as on a
// manual mapping, so its issues and review stand.
arm_mapping_from_names :: proc(rig: domain.Arm_Skeleton, hands: []Arm_Named_Hand, allocator := context.allocator) -> (mapping: domain.Hand_Mapping, error: string) {
	context.allocator = allocator
	if len(hands) == 0 {
		return {}, "Omit mapping to use detection, or supply at least one hand."
	}
	bone :: proc(rig: domain.Arm_Skeleton, name: string, required: bool) -> (int, string) {
		if strings.trim_space(name) == "" {
			return -1, required ? "bone name is required." : ""
		}
		if i := domain.arm_bone_index(rig, name); i >= 0 {
			return i, ""
		}
		return -1, strings.concatenate({"Unknown bone: ", name})
	}
	out := make([]domain.Hand_Rig, len(hands))
	for h, i in hands {
		e: string
		r := domain.Hand_Rig{side = h.side}
		if r.wrist, e = bone(rig, h.wrist, true); e != "" {return {}, e}
		if r.clavicle, e = bone(rig, h.clavicle, false); e != "" {return {}, e}
		if r.upper_arm, e = bone(rig, h.upper_arm, false); e != "" {return {}, e}
		if r.forearm, e = bone(rig, h.forearm, false); e != "" {return {}, e}
		r.helpers = make([]int, len(h.helpers))
		for name, k in h.helpers {
			if r.helpers[k], e = bone(rig, name, true); e != "" {return {}, e}
		}
		r.digits = make([]domain.Digit_Chain, len(h.digits))
		for d, k in h.digits {
			c := domain.Digit_Chain{role = d.role, extra_slot = d.extra_slot, segments = make([]int, len(d.segments))}
			for name, j in d.segments {
				if c.segments[j], e = bone(rig, name, true); e != "" {return {}, e}
			}
			if c.metacarpal, e = bone(rig, d.metacarpal, false); e != "" {return {}, e}
			if c.tip, e = bone(rig, d.tip, false); e != "" {return {}, e}
			r.digits[k] = c
		}
		out[i] = r
	}
	return domain.detect_hands(rig, out), ""
}

// A mapping by bone names, for the JSON API's reusable mapping array.
arm_mapping_names :: proc(rig: domain.Arm_Skeleton, mapping: domain.Hand_Mapping, allocator := context.allocator) -> []Arm_Named_Hand {
	context.allocator = allocator
	name :: proc(rig: domain.Arm_Skeleton, i: int) -> string {
		return i >= 0 && i < len(rig.bones) ? rig.bones[i].name : ""
	}
	out := make([]Arm_Named_Hand, len(mapping.hands))
	for h, i in mapping.hands {
		n := Arm_Named_Hand{side = h.side, wrist = name(rig, h.wrist), upper_arm = name(rig, h.upper_arm), forearm = name(rig, h.forearm), clavicle = name(rig, h.clavicle)}
		n.helpers = make([]string, len(h.helpers))
		for b, k in h.helpers {
			n.helpers[k] = name(rig, b)
		}
		n.digits = make([]Arm_Named_Digit, len(h.digits))
		for d, k in h.digits {
			nd := Arm_Named_Digit{role = d.role, metacarpal = name(rig, d.metacarpal), tip = name(rig, d.tip), extra_slot = d.extra_slot}
			nd.segments = make([]string, len(d.segments))
			for b, j in d.segments {
				nd.segments[j] = name(rig, b)
			}
			n.digits[k] = nd
		}
		out[i] = n
	}
	return out
}

// ---- baking -------------------------------------------------------------------------------

Arm_Baked :: struct {
	source_index: int,
	clip_index:   int,
	original:     domain.Arm_Clip,
	baked:        domain.Arm_Clip,
	options:      domain.Hand_Motion_Options,
	notes:        []string,
}

// Calibrates a source onto the target, or every issue standing in the way.
arm_calibrate :: proc(source: Arm_Source, target: Arm_Target, allocator := context.allocator) -> (profile: domain.Hand_Profile, error: string) {
	issues: []domain.Rig_Issue
	profile, issues = domain.calibrate_hands(source.rig, source.mapping, target.rig, target.mapping, source.palms, target.palms, allocator)
	if len(issues) > 0 {
		return {}, domain.issues_text(issues, allocator)
	}
	return profile, ""
}

// One clip onto the target, with the options the library's editor bakes with.
arm_bake :: proc(s: Services, source: Arm_Source, clip_index: int, target: Arm_Target, profile: ^domain.Hand_Profile, options: domain.Hand_Motion_Options, fps: f32 = 30, allocator := context.allocator) -> (baked: Arm_Baked, error: string) {
	context.allocator = allocator
	original: domain.Arm_Clip
	if original, error = arm_load_clip(s, source, clip_index, fps); error != "" {
		return
	}
	effective, note := domain.bake_options({source.rig, source.mapping, source.axes, source.is_model}, target.rig, target.mapping, options)
	// An FBX's arms come with no constraint to drive their twist bones.
	effective.bake_twist_bones = target.kind == .Fbx
	result: domain.Arm_Clip
	shown := source
	weapon := arm_weapon_shape(&shown, context.temp_allocator)
	contact: domain.Contact_Report
	if result, error = domain.bake_clip(profile, original, effective, allocator, &weapon, &contact); error != "" {
		return
	}
	notes := make([dynamic]string)
	append(&notes, ..profile.notes)
	if note != "" {
		append(&notes, note)
	}
	if contact.frames > 0 {
		append(&notes, fmt.aprintf("Kept the fingers out of the weapon in %d of %d frames: %.1f cm deep at most, now %.1f cm.", contact.frames, result.frames, contact.before, contact.after))
	}
	return {clip_index = clip_index, original = original, baked = result, options = effective, notes = notes[:]}, ""
}

// ---- MANO hands -----------------------------------------------------------------------------

// ManoRetargetApi.Retarget: a right-hand MANO pose (16 rest joints and 5
// tips in metres, 16 joint rotations), mirrored for a left hand, onto the
// target's hand of that side, given as bone names, parent names ("" for a
// root) and rest locals (7 per bone). The target's locals, 7 per bone in the
// same order.
arm_mano_retarget :: proc(left: bool, rest_joints, rest_tips, rotations: []f32, bones, parents: []string, rest_locals: []f32, allocator := context.allocator) -> (locals: []f32, error: string) {
	if len(rest_joints) != 48 || len(rest_tips) != 15 || len(rotations) != 64 {
		return nil, "A MANO hand needs 16 rest joints, 5 rest tips and 16 rotations."
	}
	if len(parents) != len(bones) || len(rest_locals) != len(bones) * 7 {
		return nil, "The target's names, parents and rest locals do not match."
	}
	joints: [16][3]f32
	tips: [5][3]f32
	quats: [16]quaternion128
	for i in 0 ..< 16 {
		joints[i] = {rest_joints[i * 3], rest_joints[i * 3 + 1], rest_joints[i * 3 + 2]}
		quats[i] = domain.arm_q(rotations[i * 4], rotations[i * 4 + 1], rotations[i * 4 + 2], rotations[i * 4 + 3])
	}
	for i in 0 ..< 5 {
		tips[i] = {rest_tips[i * 3], rest_tips[i * 3 + 1], rest_tips[i * 3 + 2]}
	}
	rests := make([]domain.Arm_XForm, len(bones), context.temp_allocator)
	for i in 0 ..< len(bones) {
		r := rest_locals[i * 7:]
		rests[i] = {{r[0], r[1], r[2]}, domain.arm_normalize_q(domain.arm_q(r[3], r[4], r[5], r[6]))}
	}
	target, skeleton_error := domain.arm_skeleton_make(bones, parents, rests, context.temp_allocator)
	if skeleton_error != "" {
		return nil, skeleton_error
	}
	out := make([]domain.Arm_XForm, len(target.bones), context.temp_allocator)
	if error = domain.mano_retarget(left, joints, tips, quats, target, out); error != "" {
		return nil, error
	}
	locals = make([]f32, len(bones) * 7, allocator)
	for name, i in bones {
		x := rests[i]
		if at := domain.arm_bone_index(target, name); at >= 0 {
			x = out[at]
		}
		copy(locals[i * 7:], []f32{x.pos.x, x.pos.y, x.pos.z, x.rot.x, x.rot.y, x.rot.z, x.rot.w})
	}
	return locals, ""
}
