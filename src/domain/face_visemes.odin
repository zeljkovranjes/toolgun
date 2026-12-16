// Face shapes: s&box's visemes from the transferred shapes. s&box lipsync
// (SkinnedModelRenderer's voice, the LipSync component) drives a model's
// MorphFrames named viseme_sil ... viseme_U, the 15 OVRLipSync visemes, each
// a set of morphs at weights. They are made from the source's own visemes
// when it has them (Oculus viseme shapes, the Citizen's MorphFrames), else
// from ARKit's or VRM's mouth shapes by recipe.
package domain

import "core:slice"
import "core:strings"

import "../formats/vmdl"

// s&box's viseme order (Sandbox.Visemes.MorphNameArray).
FACE_VISEMES := [15]string{"viseme_sil", "viseme_PP", "viseme_FF", "viseme_TH", "viseme_DD", "viseme_KK", "viseme_CH", "viseme_SS", "viseme_NN", "viseme_RR", "viseme_AA", "viseme_E", "viseme_I", "viseme_O", "viseme_U"}

// What the sound is, as the Citizen's prefab notes it.
FACE_VISEME_NOTES := [15]string{"silence", "p in Pat, b in Bat, m in Mat", "f in Fat, v in Vat", "th in Think", "t in Tip, d in Dip", "k in Kit, g in Get", "ch in Chin, j in Jam, sh in She", "s in Sir, z in Zeal", "n in Not, l in Lot", "r in Red", "a in Car", "e in Bed", "i in Tip", "o in Toe", "u in Book"}

Face_Viseme_Weight :: struct {
	shape:  string,
	weight: f32,
}

Face_Viseme :: struct {
	name:    string,
	note:    string,
	weights: []Face_Viseme_Weight,
}

Face_Convention :: enum u8 {
	Unknown,
	ARKit,
	VRM,
	Oculus,
	Citizen,
}

FACE_CONVENTION_NAMES := [Face_Convention]string {
	.Unknown = "its own",
	.ARKit   = "ARKit",
	.VRM     = "VRM",
	.Oculus  = "Oculus visemes",
	.Citizen = "the Citizen's",
}

// A shape name compared without case, spaces, dots or underscores, with Left
// and Right as L and R (eyeBlinkLeft, eyeBlink_L and EyeBlink_L agree).
face_shape_key :: proc(name: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, len(name), allocator)
	for r in name {
		switch r {
		case '_', ' ', '.', '-':
			continue
		case 'A' ..= 'Z':
			strings.write_rune(&b, r + 32)
		case:
			strings.write_rune(&b, r)
		}
	}
	key := strings.to_string(b)
	if strings.has_suffix(key, "left") {
		key = strings.concatenate({key[:len(key) - 4], "l"}, allocator)
	} else if strings.has_suffix(key, "right") {
		key = strings.concatenate({key[:len(key) - 5], "r"}, allocator)
	}
	return key
}

// ARKit's 52 blend shapes.
FACE_ARKIT := [52]string{
	"browDownLeft", "browDownRight", "browInnerUp", "browOuterUpLeft", "browOuterUpRight",
	"cheekPuff", "cheekSquintLeft", "cheekSquintRight",
	"eyeBlinkLeft", "eyeBlinkRight", "eyeLookDownLeft", "eyeLookDownRight", "eyeLookInLeft", "eyeLookInRight",
	"eyeLookOutLeft", "eyeLookOutRight", "eyeLookUpLeft", "eyeLookUpRight", "eyeSquintLeft", "eyeSquintRight",
	"eyeWideLeft", "eyeWideRight",
	"jawForward", "jawLeft", "jawOpen", "jawRight",
	"mouthClose", "mouthDimpleLeft", "mouthDimpleRight", "mouthFrownLeft", "mouthFrownRight", "mouthFunnel",
	"mouthLeft", "mouthLowerDownLeft", "mouthLowerDownRight", "mouthPressLeft", "mouthPressRight", "mouthPucker",
	"mouthRight", "mouthRollLower", "mouthRollUpper", "mouthShrugLower", "mouthShrugUpper", "mouthSmileLeft",
	"mouthSmileRight", "mouthStretchLeft", "mouthStretchRight", "mouthUpperUpLeft", "mouthUpperUpRight",
	"noseSneerLeft", "noseSneerRight", "tongueOut",
}

@(private = "file")
Recipe :: struct {
	viseme: int,
	shape:  string,
	weight: f32,
}

// Visemes from ARKit shapes (after the common ARKit-to-Oculus tables used for
// avatars: jaw opening for vowels, funnel and pucker for rounded sounds,
// press and roll for the lips' closures).
@(private = "file")
ARKIT_RECIPES := [?]Recipe {
	{1, "mouthClose", 0.35}, {1, "mouthPressLeft", 0.5}, {1, "mouthPressRight", 0.5}, {1, "mouthRollLower", 0.25}, {1, "mouthRollUpper", 0.2}, {1, "jawOpen", 0.05},
	{2, "mouthRollLower", 0.6}, {2, "mouthUpperUpLeft", 0.25}, {2, "mouthUpperUpRight", 0.25}, {2, "jawOpen", 0.08},
	{3, "jawOpen", 0.15}, {3, "tongueOut", 0.45}, {3, "mouthStretchLeft", 0.15}, {3, "mouthStretchRight", 0.15},
	{4, "jawOpen", 0.2}, {4, "mouthStretchLeft", 0.3}, {4, "mouthStretchRight", 0.3}, {4, "mouthSmileLeft", 0.1}, {4, "mouthSmileRight", 0.1},
	{5, "jawOpen", 0.25}, {5, "mouthStretchLeft", 0.3}, {5, "mouthStretchRight", 0.3},
	{6, "mouthFunnel", 0.6}, {6, "jawOpen", 0.15}, {6, "mouthUpperUpLeft", 0.2}, {6, "mouthUpperUpRight", 0.2}, {6, "mouthLowerDownLeft", 0.2}, {6, "mouthLowerDownRight", 0.2},
	{7, "mouthStretchLeft", 0.4}, {7, "mouthStretchRight", 0.4}, {7, "mouthSmileLeft", 0.3}, {7, "mouthSmileRight", 0.3}, {7, "jawOpen", 0.05}, {7, "mouthLowerDownLeft", 0.2}, {7, "mouthLowerDownRight", 0.2},
	{8, "jawOpen", 0.15}, {8, "mouthStretchLeft", 0.3}, {8, "mouthStretchRight", 0.3},
	{9, "mouthFunnel", 0.3}, {9, "mouthPucker", 0.3}, {9, "jawOpen", 0.15},
	{10, "jawOpen", 0.6}, {10, "mouthLowerDownLeft", 0.3}, {10, "mouthLowerDownRight", 0.3}, {10, "mouthUpperUpLeft", 0.15}, {10, "mouthUpperUpRight", 0.15},
	{11, "jawOpen", 0.3}, {11, "mouthStretchLeft", 0.5}, {11, "mouthStretchRight", 0.5}, {11, "mouthSmileLeft", 0.25}, {11, "mouthSmileRight", 0.25},
	{12, "jawOpen", 0.2}, {12, "mouthStretchLeft", 0.5}, {12, "mouthStretchRight", 0.5}, {12, "mouthSmileLeft", 0.45}, {12, "mouthSmileRight", 0.45},
	{13, "jawOpen", 0.4}, {13, "mouthFunnel", 0.6},
	{14, "jawOpen", 0.15}, {14, "mouthPucker", 0.8}, {14, "mouthFunnel", 0.3},
}

// Visemes from VRM's five vowels (aa ih ou ee oh; VRM 0's a i u e o), the
// consonants as blends of them.
@(private = "file")
VRM_RECIPES := [?]Recipe {
	{1, "ou", 0.15},
	{2, "ih", 0.35},
	{3, "aa", 0.2}, {3, "ih", 0.3},
	{4, "ih", 0.4}, {4, "aa", 0.15},
	{5, "aa", 0.3}, {5, "ih", 0.25},
	{6, "ou", 0.5}, {6, "ih", 0.3},
	{7, "ih", 0.6},
	{8, "aa", 0.2}, {8, "ih", 0.3},
	{9, "ou", 0.4}, {9, "oh", 0.2},
	{10, "aa", 1},
	{11, "ee", 1},
	{12, "ih", 1},
	{13, "oh", 1},
	{14, "ou", 1},
}

@(private = "file")
VRM0_VOWELS := [5][2]string{{"aa", "a"}, {"ih", "i"}, {"ou", "u"}, {"ee", "e"}, {"oh", "o"}}

// Which naming a source's shapes follow.
face_convention :: proc(names: []string, has_citizen_frames: bool) -> Face_Convention {
	if has_citizen_frames {
		return .Citizen
	}
	keys := make(map[string]bool, len(names), context.temp_allocator)
	for n in names {
		keys[face_shape_key(n)] = true
	}
	oculus := 0
	for v in FACE_VISEMES {
		if keys[face_shape_key(v)] {
			oculus += 1
		}
	}
	if oculus >= 10 {
		return .Oculus
	}
	arkit := 0
	for a in FACE_ARKIT {
		if keys[face_shape_key(a)] {
			arkit += 1
		}
	}
	if arkit >= 20 {
		return .ARKit
	}
	vrm := 0
	for v in VRM0_VOWELS {
		if keys[v[0]] || keys[v[1]] {
			vrm += 1
		}
	}
	if vrm >= 3 {
		return .VRM
	}
	return .Unknown
}

// The resource compiler generates a flex rule from every delta state. A
// dotted name parses in DMX but not on the left of that rule. Keep legal
// names first, and resolve collisions once for the whole model and its poses.
// Only the export-local frame weights may be changed in place.
face_export_meshes :: proc(meshes: []Mesh, frames: []vmdl.Morph_Frame) -> []Mesh {
	context.allocator = context.temp_allocator
	taken, unsafe := make([dynamic]string), make([dynamic]string)
	for mesh in meshes {
		for m in mesh.morphs {
			if m.name != "" && !(m.name[0] >= '0' && m.name[0] <= '9') && vmdl.compiled_node_name(m.name) == m.name {
				append(&taken, m.name)
			} else {
				append(&unsafe, m.name)
			}
		}
	}
	if len(unsafe) == 0 {
		return meshes
	}
	names := make(map[string]string, len(unsafe))
	for raw in unsafe {
		if raw in names {
			continue
		}
		base := vmdl.compiled_node_name(raw)
		if base == "" || base[0] >= '0' && base[0] <= '9' {
			base = strings.concatenate({"morph_", base})
		}
		name, _ := unique_name(base, taken[:])
		names[raw] = name
		append(&taken, name)
	}
	out := slice.clone(meshes)
	for &mesh in out {
		copied := false
		for m, i in mesh.morphs {
			if name, ok := names[m.name]; ok {
				if !copied {
					mesh.morphs = slice.clone(mesh.morphs)
					copied = true
				}
				mesh.morphs[i].name = name
			}
		}
	}
	for frame in frames {
		for &w in frame.weights {
			if name, ok := names[w.morph]; ok {
				w.morph = name
			}
		}
	}
	return out
}

// DMX controls are shared by name across meshes. Preserve authored expression
// weights as poses, and resolve speech recipes down to those same controls.
model_face_frames :: proc(meshes: []Mesh, expressions: []Expression, allocator := context.temp_allocator) -> []vmdl.Morph_Frame {
	context.allocator = allocator
	names := make([dynamic]string, context.temp_allocator)
	for mesh in meshes {
		for morph in mesh.morphs {
			append(&names, morph.name)
		}
	}
	if len(names) == 0 {
		return nil
	}
	poses := make([dynamic]vmdl.Morph_Frame, 0, len(expressions) + len(FACE_VISEMES))
	for expression in expressions {
		weights := make([dynamic]vmdl.Morph_Weight, 0, len(expression.binds))
		for b in expression.binds {
			name := meshes[b.mesh].morphs[b.morph].name
			duplicate := false
			for &w in weights {
				if w.morph == name {
					w.weight = max(w.weight, b.weight)
					duplicate = true
					break
				}
			}
			if !duplicate {
				append(&weights, vmdl.Morph_Weight{name, b.weight})
			}
		}
		if len(weights) > 0 {
			append(&poses, vmdl.Morph_Frame{name = expression.name, weights = weights[:]})
			append(&names, expression.name)
		}
	}
	speech, _ := face_visemes(names[:], nil, context.temp_allocator)
	authored := poses[:]
	viseme: for v in speech {
		for pose in authored {
			if strings.equal_fold(pose.name, v.name) {
				continue viseme
			}
		}
		weights := make([dynamic]vmdl.Morph_Weight, 0, len(v.weights))
		shape: for w in v.weights {
			for pose in authored {
				if pose.name == w.shape {
					for bind in pose.weights {
						append(&weights, vmdl.Morph_Weight{bind.morph, bind.weight * w.weight})
					}
					continue shape
				}
			}
			append(&weights, vmdl.Morph_Weight{w.shape, w.weight})
		}
		append(&poses, vmdl.Morph_Frame{name = v.name, note = v.note, weights = weights[:]})
	}
	return poses[:]
}

// The visemes for the transferred shapes (by their names), from the
// source's own frames when given (each kept with the shapes it uses that
// came across), else by the convention's recipes. Unknown conventions get
// none.
face_visemes :: proc(names: []string, frames: []Face_Viseme, allocator := context.allocator) -> (visemes: []Face_Viseme, convention: Face_Convention) {
	context.allocator = allocator
	convention = face_convention(names, len(frames) > 0)
	by_key := make(map[string]string, len(names), context.temp_allocator)
	for n in names {
		by_key[face_shape_key(n)] = n
	}
	out := make([dynamic]Face_Viseme)
	switch convention {
	case .Unknown:
		return nil, convention
	case .Citizen:
		for f in frames {
			weights := make([dynamic]Face_Viseme_Weight)
			for w in f.weights {
				if name, ok := by_key[face_shape_key(w.shape)]; ok {
					append(&weights, Face_Viseme_Weight{name, w.weight})
				}
			}
			append(&out, Face_Viseme{name = f.name, note = f.note, weights = weights[:]})
		}
		return out[:], convention
	case .Oculus:
		for v, i in FACE_VISEMES {
			weights := make([dynamic]Face_Viseme_Weight)
			if name, ok := by_key[face_shape_key(v)]; ok && i > 0 {
				append(&weights, Face_Viseme_Weight{name, 1})
			}
			append(&out, Face_Viseme{name = v, note = FACE_VISEME_NOTES[i], weights = weights[:]})
		}
		return out[:], convention
	case .ARKit, .VRM:
		recipes := convention == .ARKit ? ARKIT_RECIPES[:] : VRM_RECIPES[:]
		for v, i in FACE_VISEMES {
			weights := make([dynamic]Face_Viseme_Weight)
			for r in recipes {
				if r.viseme != i {
					continue
				}
				name, ok := by_key[face_shape_key(r.shape)]
				if !ok && convention == .VRM {
					for vowel in VRM0_VOWELS {
						if vowel[0] == r.shape {
							name, ok = by_key[vowel[1]]
						}
					}
				}
				if ok {
					append(&weights, Face_Viseme_Weight{name, r.weight})
				}
			}
			append(&out, Face_Viseme{name = v, note = FACE_VISEME_NOTES[i], weights = weights[:]})
		}
		return out[:], convention
	}
	return out[:], convention
}
