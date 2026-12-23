package weapon

import "core:strconv"
import "core:strings"

import "../../jsondoc"

// The s&box characters a weapon is held by: their skeleton and the holdtype
// poses their animgraph plays, exported from the editor (the library's
// "dump-poses" gate case). Engine space: inches, X forward, Z up.
Character_Kind :: enum u8 {
	Citizen,
	Human,
}

CHARACTER_NAMES := [Character_Kind]string {
	.Citizen = "citizen",
	.Human   = "human",
}

// The models s&box ships for them. Both pose dumps are taken from these
// models in game: each holdtype's idle, sampled at the same time for both.
CHARACTER_MODELS := [Character_Kind]string {
	.Citizen = "models/citizen/citizen.vmdl",
	.Human   = "models/citizen_human/human.vmdl",
}

@(private = "file")
POSE_DATA := [Character_Kind]string {
	.Citizen = #load("data/pose_citizen.json", string),
	.Human   = #load("data/pose_human.json", string),
}

Character_Data :: struct {
	kind:     Character_Kind,
	// The character's model, as the engine names it.
	model:    string,
	skeleton: Skeleton,
	// Holdtype pose name (Pistol, Rifle, Shotgun, Melee, Launcher) to its locals.
	poses:    map[string][]XForm,
}

character_kind_from :: proc(name: string) -> (Character_Kind, bool) {
	for n, k in CHARACTER_NAMES {
		if strings.equal_fold(n, name) {
			return k, true
		}
	}
	return .Citizen, false
}

// The character's skeleton and hold poses from the embedded dump.
character_load :: proc(kind: Character_Kind, allocator := context.allocator) -> (c: Character_Data, error: string) {
	c, error = character_parse(POSE_DATA[kind], allocator)
	c.kind = kind
	c.model = CHARACTER_MODELS[kind]
	return
}

// A pose dump: a skeleton and its named poses.
@(private)
character_parse :: proc(text: string, allocator := context.allocator) -> (c: Character_Data, error: string) {
	context.allocator = allocator
	value, parse_error, ok := jsondoc.parse(text, context.temp_allocator)
	if !ok {
		return {}, parse_error
	}
	root, _ := value.(jsondoc.Object)
	xform :: proc(v: jsondoc.Value) -> XForm {
		a, _ := v.(jsondoc.Array)
		n: [7]f32
		for x, i in a {
			if i < 7 {
				if s, is := x.(jsondoc.Number); is {
					n[i], _ = strconv.parse_f32(string(s))
				}
			}
		}
		return {{n[0], n[1], n[2]}, q_normalize(quat(n[3], n[4], n[5], n[6]))}
	}
	bones_value, _ := jsondoc.get(root, "bones")
	bones, _ := bones_value.(jsondoc.Array)
	defs := make([]Bone_Def, len(bones), context.temp_allocator)
	for b, i in bones {
		o, _ := b.(jsondoc.Object)
		name, _ := jsondoc.get(o, "name")
		parent, _ := jsondoc.get(o, "parent")
		local, _ := jsondoc.get(o, "local")
		defs[i] = {strings.clone(name.(string) or_else ""), strings.clone(parent.(string) or_else ""), xform(local)}
	}
	if c.skeleton, error = skeleton_create(defs); error != "" {
		return
	}
	order := make([]int, len(defs), context.temp_allocator)
	for d, i in defs {
		order[i] = index_of(c.skeleton, d.name)
	}
	c.poses = make(map[string][]XForm)
	poses_value, _ := jsondoc.get(root, "poses")
	for p in poses_value.(jsondoc.Object) or_else nil {
		frames, _ := p.value.(jsondoc.Array)
		locals := rest_locals(c.skeleton)
		for x, i in frames {
			if i < len(order) && order[i] >= 0 {
				locals[order[i]] = xform(x)
			}
		}
		c.poses[strings.clone(p.key)] = locals
	}
	return c, ""
}

// How much bigger the character's hands are than the Human's, wrist to
// fingertip (Scale_Fit.Character): 1 for the Human, whose proportions are
// a real person's; above 1 for the Citizen's big hands.
character_hand_fit :: proc(c: ^Character_Data) -> f32 {
	if c.kind == .Human {
		return 1
	}
	human, error := character_load(.Human, context.temp_allocator)
	if error != "" {
		return 1
	}
	theirs, ok := hand_rig_build(&c.skeleton, .Right, context.temp_allocator)
	ours, human_ok := hand_rig_build(&human.skeleton, .Right, context.temp_allocator)
	if !ok || !human_ok || ours.hand_length < 1e-3 {
		return 1
	}
	return theirs.hand_length / ours.hand_length
}

// The dumped pose a holdtype plays (EnginePoses.Pose): the item and fists
// holds were not dumped, so they take the pistol and melee stances.
hold_pose_key :: proc(hold_type: int) -> string {
	switch hold_type {
	case 1, 4: return "Pistol"
	case 3: return "Shotgun"
	case 5, 6: return "Melee"
	case 7: return "Launcher"
	}
	return "Rifle"
}

// The character in a holdtype's stance, as the grip solver's reference.
character_hold_pose :: proc(c: ^Character_Data, hold_type: int, allocator := context.allocator) -> Character_Pose {
	locals, ok := c.poses[hold_pose_key(hold_type)]
	if !ok {
		return character_rest(&c.skeleton, allocator)
	}
	copy := make([]XForm, len(locals), allocator)
	for l, i in locals {
		copy[i] = l
	}
	return character_pose(&c.skeleton, copy, allocator)
}
