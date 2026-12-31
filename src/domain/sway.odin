// Sway finds loose chains on any skeleton and gives each bone a physics body,
// held to the body before it by a joint, most often a soft weld that springs
// back to its pose.
package domain

import "core:math"
import "core:math/linalg"
import "core:strings"

// What a chain is taken for, and so how it starts out.
Sway_Preset :: enum u8 {
	Off,
	Tail,
	Hair,
	Ears,
	Bounce,
	Skirt,
	Fluff,
	Ribbon,
	Charm,
	Whisker,
	Antenna,
	Wingtip,
	Tentacle,
	Flap,
	Wire,
}

// Stable words shared by --set, JSON and the model's chain folders.
SWAY_PRESET_WORDS := [Sway_Preset]string {
	.Off      = "off",
	.Tail     = "tail",
	.Hair     = "hair",
	.Ears     = "ears",
	.Bounce   = "bounce",
	.Skirt    = "skirt",
	.Fluff    = "fluff",
	.Ribbon   = "ribbon",
	.Charm    = "charm",
	.Whisker  = "whisker",
	.Antenna  = "antenna",
	.Wingtip  = "wingtip",
	.Tentacle = "tentacle",
	.Flap     = "flap",
	.Wire     = "wire",
}

Sway_Settings :: struct {
	on:        bool,
	// The spring back to the pose: how many times a second a bone swings
	// about it when nothing slows it.
	stiffness: f32,
	// What slows the swing: 1 settles without swinging past, less overshoots.
	damping:   f32,
}

SWAY_PRESETS := [Sway_Preset]Sway_Settings {
	.Off      = {},
	.Tail     = {on = true, stiffness = 5, damping = 0.6},
	.Hair     = {on = true, stiffness = 3, damping = 0.6},
	.Ears     = {on = true, stiffness = 4, damping = 0.5},
	.Bounce   = {on = true, stiffness = 3, damping = 0.3},
	.Skirt    = {on = true, stiffness = 1.5, damping = 0.9},
	.Fluff    = {on = true, stiffness = 5, damping = 0.5},
	.Ribbon   = {on = true, stiffness = 1.2, damping = 0.75},
	.Charm    = {on = true, stiffness = 0.7, damping = 0.45},
	.Whisker  = {on = true, stiffness = 5, damping = 0.7},
	.Antenna  = {on = true, stiffness = 4, damping = 0.3},
	.Wingtip  = {on = true, stiffness = 5, damping = 0.8},
	.Tentacle = {on = true, stiffness = 4, damping = 0.85},
	.Flap     = {on = true, stiffness = 1.2, damping = 0.8},
	.Wire     = {on = true, stiffness = 2, damping = 1},
}

// What the presets were up to 0.1.53, whose chains swung far slower than their
// stiffness said: how an old model's settings are told apart and brought over.
@(private)
SWAY_OLD_PRESETS := #partial [Sway_Preset]Sway_Settings {
	.Tail     = {on = true, stiffness = 5, damping = 0.6},
	.Hair     = {on = true, stiffness = 8, damping = 0.8},
	.Ears     = {on = true, stiffness = 18, damping = 1},
	.Bounce   = {on = true, stiffness = 12, damping = 0.5},
	.Skirt    = {on = true, stiffness = 4, damping = 0.9},
	.Fluff    = {on = true, stiffness = 14, damping = 0.7},
	.Ribbon   = {on = true, stiffness = 6, damping = 0.75},
	.Charm    = {on = true, stiffness = 7, damping = 0.45},
	.Whisker  = {on = true, stiffness = 24, damping = 0.95},
	.Antenna  = {on = true, stiffness = 10, damping = 0.55},
	.Wingtip  = {on = true, stiffness = 16, damping = 0.9},
	.Tentacle = {on = true, stiffness = 3, damping = 0.85},
}

SWAY_STIFFNESS_RANGE :: [2]f32{0.5, 40}
SWAY_DAMPING_RANGE :: [2]f32{0.05, 2}

// How much softer a chain's last bone is than its first.
SWAY_TAPER :: 0.4

// One strand: bones in a line, swayed alike.
Sway_Chain :: struct {
	// Its first bone's name.
	name:     string,
	// What the user calls it ("" for its bone's name) and the colour they
	// gave it (tinted false leaves it to its preset's).
	label:    string,
	tint:     [3]u8,
	tinted:   bool,
	// From the body outwards, and how thick the skin around each is.
	bones:    []int,
	radii:    []f32,
	// The body bone it hangs from, -1 for none.
	attach:   int,
	preset:   Sway_Preset,
	settings: Sway_Settings,
	// The joint that holds its bones: the preset's own, or one set by hand,
	// which a preset leaves as it is.
	hold:     Sway_Hold,
	// The settings are no longer the preset's own.
	custom:   bool,
	// Set by hand or read from the model: detection leaves it as it is.
	edited:   bool,
	// From the first bone to the end of what the last one carries, in model
	// units; that last stretch alone, and the way it points.
	length:   f32,
	tip:      f32,
	tip_way:  [3]f32,
	// The way it opens if it is a flap: across its width (out, in the model),
	// the axis that is, and whether it is that way's side (1) or the other
	// (-1) that leads away from the bone it hangs from; 0 where neither does.
	out:      [3]f32,
	face:     Sway_Axis,
	side:     int,
	// The bone its far end is fastened to as well, by name; "" for none.
	end:      Sway_End,
	// Why it was taken for its preset.
	reason:   string,
}

Sway_End :: struct {
	bone: int,
	name: string,
}

// A preset's settings for a chain of this length on a body this tall: a long
// chain sways slower than a short one, as a pendulum does.
sway_preset_settings :: proc(preset: Sway_Preset, length, height: f32) -> Sway_Settings {
	return sway_sized(SWAY_PRESETS[preset], length, height)
}

@(private)
sway_sized :: proc(settings: Sway_Settings, length, height: f32) -> Sway_Settings {
	s := settings
	if s.on && length > 0 && height > 0 {
		s.stiffness = math.round(s.stiffness * clamp(math.sqrt(height * 0.15 / length), 0.6, 1.5) * 2) / 2
	}
	return s
}

// How far a flap's hinge opens: a single cover as far as a door, each bone of
// a longer one less, as their turns add up. And how far it gives inwards.
@(private = "file")
SWAY_FLAP_OUT :: 90
@(private = "file")
SWAY_FLAP_BONE_OUT :: 45
@(private = "file")
SWAY_FLAP_IN :: 5

// The joint a preset brings: a flap turns on a hinge across its width and
// opens away from the body, a wire bends any way but hardly twists, or its skin
// wrings; everything else springs back from any side.
sway_preset_hold :: proc(chain: Sway_Chain, preset: Sway_Preset) -> Sway_Hold {
	#partial switch preset {
	case .Flap:
		out: f32 = len(chain.bones) > 1 ? SWAY_FLAP_BONE_OUT : SWAY_FLAP_OUT
		return {
			joint = .Revolute,
			axis  = chain.face,
			way   = chain.face == .Width ? chain.out : {},
			low   = chain.side > 0 ? -SWAY_FLAP_IN : -out,
			high  = chain.side < 0 ? SWAY_FLAP_IN : out,
		}
	case .Wire:
		return {joint = .Conical, loose = true, swing = 45, twist = 10}
	}
	return SWAY_HOLDS[.Weld]
}

// A joint as it starts out on a chain: the way its preset has it, if that is
// the preset's joint.
sway_joint_hold :: proc(chain: Sway_Chain, joint: Sway_Joint) -> Sway_Hold {
	own := sway_preset_hold(chain, chain.preset)
	return own.joint == joint ? own : SWAY_HOLDS[joint]
}

// A joint set by hand stays; one the last preset brought goes with it.
sway_set_preset :: proc(chain: ^Sway_Chain, preset: Sway_Preset, height: f32) {
	if sway_same_hold(chain.hold, sway_preset_hold(chain^, chain.preset)) {
		chain.hold = sway_preset_hold(chain^, preset)
	}
	chain.preset = preset
	chain.settings = sway_preset_settings(preset, chain.length, height)
	chain.custom = false
}

// Use the mapper's word boundaries, not substring matches: "chair" is not
// hair, "tailgate" is not a tail, and an FBX namespace is not the bone.
@(private = "file")
sway_words :: proc(name: string, storage: []string) -> []string {
	local := name[strings.last_index_any(name, ":|") + 1:]
	words := storage[:split_words(local, storage)]
	for &w in words {
		w = strings.to_lower(w, context.temp_allocator)
	}
	return words
}

@(private = "file")
has_word :: proc(words: []string, wanted: ..string) -> bool {
	for w in words {
		for want in wanted {
			if w == want {
				return true
			}
		}
	}
	return false
}

// Unlike retargeting, a "tip", "end" or "jiggle" can be a real loose bone.
@(private)
sway_helper :: proc(words: []string) -> bool {
	for w in words {
		if strings.contains(w, "twist") || strings.contains(w, "helper") || strings.contains(w, "corrective") ||
		   strings.has_prefix(w, "ik") || strings.has_suffix(w, "ik") || strings.has_prefix(w, "ctrl") || strings.has_suffix(w, "ctrl") {
			return true
		}
	}
	return has_word(words, "roll", "fk", "effector", "target", "pole", "constraint", "control", "driver", "drv", "mch", "org", "nub",
	                "aim", "attach", "attachment", "socket", "weapon", "camera", "hold", "prop", "matrix", "locator", "handle")
}

@(private)
sway_is_helper :: proc(name: string) -> bool {
	storage: [16]string
	return sway_helper(sway_words(name, storage[:]))
}

@(private)
Sway_Hint :: struct {
	preset: Sway_Preset,
	// A control or socket, a structural part of the body, or a wing
	// (only its tip is loose without an explicit edit).
	helper, body, wing: bool,
	// Loose where it hangs down, which its place says and not its name.
	strap:              bool,
}

@(private)
sway_hint :: proc(name: string, kind: Role_Kind, on_wing: bool) -> (hint: Sway_Hint) {
	if soft_is(name) {
		return {preset = .Bounce}
	}
	storage: [16]string
	words := sway_words(name, storage[:])
	if sway_helper(words) {
		return {helper = true}
	}
	wing := has_word(words, "wing", "wings", "wingtip", "wingtips", "forewing", "hindwing")
	if wing || on_wing && has_word(words, "tip", "tips") {
		if has_word(words, "tip", "tips", "wingtip", "wingtips") {
			return {preset = .Wingtip}
		}
		return {body = true, wing = true}
	}
	// An aircraft's, not cloth.
	if on_wing && has_word(words, "flap", "flaps") {
		return {body = true}
	}
	// Even a named strand must not pull a locomotion chain or mechanism.
	if has_word(words, "leg", "legs", "foreleg", "hindleg", "arm", "elbow", "knee", "paw", "paws", "hoof", "hooves", "hock",
	            "foot", "toe", "ankle", "thigh", "shin", "calf", "coxa", "femur", "tibia", "tarsus", "claw", "talon", "fin",
	            "wheel", "axle", "rotor", "rudder", "gear", "gate", "light") {
		return {body = true}
	}
	hint.strap = has_word(words, "strap", "straps", "sling")
	switch {
	case has_word(words, "fluff", "fluffy", "tuft", "tufts"):
		hint.preset = .Fluff
	case has_word(words, "ribbon", "ribbons"):
		hint.preset = .Ribbon
	case has_word(words, "charm", "charms", "pendant", "collarcharm"):
		hint.preset = .Charm
	case has_word(words, "whisker", "whiskers", "vibrissa", "vibrissae"):
		hint.preset = .Whisker
	case has_word(words, "antenna", "antennae", "antennas", "feeler", "feelers"):
		hint.preset = .Antenna
	case has_word(words, "tentacle", "tentacles", "tendril"):
		hint.preset = .Tentacle
	case has_word(words, "hair", "ponytail", "pigtail", "twintail", "braid", "braids", "ahoge", "fringe", "strand", "beard", "bang", "bangs", "mane"):
		hint.preset = .Hair
	case has_word(words, "tail", "tails", "tailbase", "tailtip"):
		hint.preset = .Tail
	case has_word(words, "ear", "ears", "eartip"):
		hint.preset = .Ears
	case has_word(words, "flap", "flaps", "mudflap", "mudflaps"):
		hint.preset = .Flap
	case has_word(words, "wire", "wires", "cable", "cables", "cord", "cords", "hose", "hoses", "rope", "ropes", "tether", "lanyard", "drawstring", "drawstrings", "shoelace", "shoelaces"):
		hint.preset = .Wire
	case has_word(words, "skirt", "dress", "cloak", "coat", "scarf", "sleeve", "tassel", "apron", "tabard", "poncho", "kilt", "veil", "cape", "robe", "cloth", "hood", "loin"):
		hint.preset = .Skirt
	case has_word(words, "breast", "boob", "belly", "tummy", "jiggle", "bounce", "bust", "butt"):
		hint.preset = .Bounce
	case:
		hint.body = kind >= .Hips && kind <= .Pinky || kind == .Jaw ||
		            has_word(words, "root", "body", "trunk", "thorax", "spine", "pelvis", "head", "neck", "chest", "tailbone")
		for w in words {
			for part in ([?]string{"eye", "brow", "jaw", "teeth", "tooth", "tongue", "cheek", "nose", "mouth", "pupil", "iris"}) {
				hint.body ||= strings.has_prefix(w, part)
			}
		}
		hint.body ||= has_word(words, "lid", "lids", "lip", "lips", "face", "ulna", "bicep", "glute")
	}
	return
}

// Only use the old positional guesses on a convincingly mapped upright
// human. Four legs can map as arms and legs, and wings can map as hands.
@(private = "file")
sway_humanoid :: proc(rig: Rig, mapping: Bone_Mapping, hints: []Sway_Hint) -> bool {
	if !named_humanoid(mapping) {
		return false
	}
	for bone in mapping.bones {
		if bone < 0 {
			continue
		}
		if bone >= len(hints) || hints[bone].wing || hints[bone].preset != .Off {
			return false
		}
	}
	for arm in ([2][3]Role{{.Upper_Arm_L, .Forearm_L, .Hand_L}, {.Upper_Arm_R, .Forearm_R, .Hand_R}}) {
		recognised := false
		for role in arm {
			b := mapping.bones[role]
			arm_bone := rig.names[b].kind >= .Upper_Arm && rig.names[b].kind <= .Hand
			if hints[b].helper || hints[b].body && !arm_bone {
				return false
			}
			recognised ||= arm_bone
		}
		if !recognised {
			return false
		}
	}
	return upright(rig, mapping)
}

@(private = "file")
Body_Place :: enum {
	None,
	Head,
	Chest,
	Hips,
	Limb,
}

@(private = "file")
place_of :: proc(role: int) -> Body_Place {
	if role < 0 {
		// A root or a pelvis above the hips' own bone.
		return .Hips
	}
	#partial switch Role(role) {
	case .Head, .Neck:
		return .Head
	case .Spine_2, .Spine_3, .Clavicle_L, .Clavicle_R:
		return .Chest
	case .Hips, .Spine_1:
		return .Hips
	}
	return .Limb
}

// A name starts a loose strand anywhere on the tree. Unnamed bones can
// continue it but cannot lead into it. Only a trusted human mapping also
// suggests unnamed strands by where they hang. Allocates in allocator.
sway_detect :: proc(skeleton: Skeleton, meshes: []Mesh, mapping: Bone_Mapping, allocator := context.allocator) -> (chains: [dynamic]Sway_Chain, height: f32) {
	context.allocator = allocator
	chains = make([dynamic]Sway_Chain)
	n := len(skeleton.bones)
	if n == 0 {
		return
	}
	rig := analyze(skeleton, context.temp_allocator)
	hints := make([]Sway_Hint, n, context.temp_allocator)
	low, high := rig.position[0], rig.position[0]
	for b, i in skeleton.bones {
		hints[i] = sway_hint(b.name, rig.names[i].kind, b.parent >= 0 && hints[b.parent].wing)
		if b.parent >= 0 && hints[b.parent].helper && !hints[i].body {
			hints[i].helper = true
		}
		low, high = linalg.min(low, rig.position[i]), linalg.max(high, rig.position[i])
	}
	human := sway_humanoid(rig, mapping, hints)
	role_of: []int
	// Where on the body each bone is; none on a rig that is not a human's.
	place_of_bone := make([]Body_Place, n, context.temp_allocator)
	if human {
		role_of = make([]int, n, context.temp_allocator)
		for &r in role_of {
			r = -1
		}
		for bone, role in mapping.bones {
			if bone >= 0 {
				role_of[bone] = int(role)
			}
		}
	}
	// A bone carrying a structural descendant is not itself a loose
	// strand, even if a misleading name or a gap in the mapping says so.
	body := make([]bool, n, context.temp_allocator)
	for i := n - 1; i >= 0; i -= 1 {
		p := skeleton.bones[i].parent
		body[i] ||= p < 0 || hints[i].body || human && role_of[i] >= 0
		if p >= 0 && body[i] {
			body[p] = true
		}
	}
	skin := sway_skin(skeleton, meshes, rig.position)
	if !human {
		low, high = linalg.min(low, skin.low), linalg.max(high, skin.high)
	}
	// A horizontal rig (rope, serpent, spread wings) may have no height.
	extent := high - low
	height = max(human ? rig.height : max(extent.x, extent.y, extent.z), 1e-3)
	extra := make([]bool, n, context.temp_allocator)
	next := make([]int, n, context.temp_allocator)
	loose := 0
	for b, i in skeleton.bones {
		next[i] = -1
		p := b.parent
		if human {
			if role_of[i] >= 0 || p < 0 {
				place_of_bone[i] = place_of(role_of[i])
			} else {
				place_of_bone[i] = place_of_bone[p]
			}
		}
		if body[i] || hints[i].helper || skin.skinned && !skin.carries[i] {
			continue
		}
		if hints[i].preset == .Off {
			if extra[p] {
				hints[i].preset = hints[p].preset
			} else if (!human || !body[p] || place_of_bone[p] == .Limb) && !hints[i].strap {
				continue
			}
		}
		extra[i] = true
		loose += 1
		// A fork or a change of preset starts a new chain, welded to
		// the actual parent, not to some distant mapped ancestor.
		if extra[p] {
			next[p] = next[p] == -1 && hints[i].preset == hints[p].preset ? i : -2
		}
	}
	if loose == 0 {
		return
	}
	// One pool for all strands, including rigs with many one-bone tufts.
	strand := make([]int, loose)
	radii := make([]f32, loose)
	used := 0
	for b, i in skeleton.bones {
		if !extra[i] || next[b.parent] == i {
			continue
		}
		first := used
		for at := i; at >= 0; at = next[at] {
			strand[used] = at
			used += 1
		}
		bones := strand[first:used]
		chain := Sway_Chain {
			name   = b.name,
			bones  = bones,
			radii  = radii[first:used],
			attach = b.parent,
			preset = hints[i].preset,
		}
		sway_set_tip(&chain, skin, rig.position, rig.up, height)
		sway_measure(&chain, rig.position)
		if chain.preset != .Off {
			chain.reason = "the strand's name"
		}
		append(&chains, chain)
	}
	sway_fit(chains[:], meshes, rig, height)
	// A ring of unnamed chains around the hips is a skirt.
	around_hips := 0
	for c in chains {
		if c.preset == .Off && len(c.bones) >= 2 && place_of_bone[c.attach] == .Hips {
			around_hips += 1
		}
	}
	for &c in chains {
		if c.preset == .Off {
			first, last := rig.position[c.bones[0]], rig.position[c.bones[len(c.bones) - 1]]
			run := last - first
			// A strap hangs loose only where it hangs down: one round the chin
			// or over a shoulder is held at both ends, and stays off.
			strap := hints[c.bones[0]].strap
			if strap && place_of_bone[c.attach] != .Head && rig.names[c.attach].kind != .Head && len(c.bones) >= 2 && linalg.dot(linalg.normalize(run), rig.up) < -0.8 {
				c.preset, c.reason = .Wire, "the strand's name, as it hangs down"
			}
			back := linalg.length(run) > 0 && linalg.dot(linalg.normalize(run), rig.forward) < -0.3
			switch strap ? .None : place_of_bone[c.attach] {
			case .Head:
				if len(c.bones) >= 2 {
					c.preset, c.reason = .Hair, "it hangs from the head"
				}
			case .Chest:
				front := linalg.dot(first - rig.position[c.attach], rig.forward) > 0
				switch {
				case len(c.bones) >= 3:
					c.preset, c.reason = .Skirt, "a long chain on the chest"
				case front:
					c.preset, c.reason = .Bounce, "it sits on the chest"
				}
			case .Hips:
				switch {
				case len(c.bones) < 2:
				case around_hips >= 4:
					c.preset, c.reason = .Skirt, "a ring of chains around the hips"
				case back:
					c.preset, c.reason = .Tail, "it trails behind the hips"
				case:
					c.preset, c.reason = .Skirt, "it hangs from the hips"
				}
			case .Limb, .None:
			}
		}
		preset := c.preset
		c.preset = .Off
		sway_set_preset(&c, preset, height)
	}
	return
}
