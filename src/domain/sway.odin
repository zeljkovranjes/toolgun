// Sway: finds the chains of bones a humanoid's skeleton does not account for
// (a tail, hair, a skirt), says what each one is, and gives it what s&box
// sways it with: a physics body on each bone, held to the body before it by a
// soft weld, a spring that returns it to its pose.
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
	.Off    = {},
	.Tail   = {on = true, stiffness = 5, damping = 0.6},
	.Hair   = {on = true, stiffness = 8, damping = 0.8},
	.Ears   = {on = true, stiffness = 18, damping = 1},
	.Bounce = {on = true, stiffness = 12, damping = 0.5},
	.Skirt  = {on = true, stiffness = 4, damping = 0.9},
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
	// The settings are no longer the preset's own.
	custom:   bool,
	// Set by hand or read from the model: detection leaves it as it is.
	edited:   bool,
	// From the first bone to the end of what the last one carries, in model
	// units; that last stretch alone, and the way it points.
	length:   f32,
	tip:      f32,
	tip_way:  [3]f32,
	// Why it was taken for its preset.
	reason:   string,
}

// A preset's settings for a chain of this length on a body this tall: a long
// chain sways slower than a short one, as a pendulum does.
sway_preset_settings :: proc(preset: Sway_Preset, length, height: f32) -> Sway_Settings {
	s := SWAY_PRESETS[preset]
	if s.on && length > 0 && height > 0 {
		s.stiffness = math.round(s.stiffness * clamp(math.sqrt(height * 0.15 / length), 0.6, 1.5) * 2) / 2
	}
	return s
}

sway_set_preset :: proc(chain: ^Sway_Chain, preset: Sway_Preset, height: f32) {
	chain.preset = preset
	chain.settings = sway_preset_settings(preset, chain.length, height)
	chain.custom = false
}

// A bone's name as lower-case words: split at anything but a letter, and
// where a capital follows a small letter (ButtTail: butt, tail).
@(private = "file")
name_words :: proc(name: string) -> []string {
	words := make([dynamic]string, context.temp_allocator)
	start := -1
	for i := 0; i <= len(name); i += 1 {
		letter := i < len(name) && (name[i] >= 'a' && name[i] <= 'z' || name[i] >= 'A' && name[i] <= 'Z')
		camel := letter && start >= 0 && i > start && name[i] >= 'A' && name[i] <= 'Z' && name[i - 1] >= 'a' && name[i - 1] <= 'z'
		if (!letter || camel) && start >= 0 {
			append(&words, strings.to_lower(name[start:i], context.temp_allocator))
			start = -1
		}
		if letter && start < 0 {
			start = i
		}
	}
	return words[:]
}

@(private = "file")
Word_Match :: enum {
	Whole,
	Starts,
	Holds,
}

@(private = "file")
has_word :: proc(words: []string, match: Word_Match, wanted: ..string) -> bool {
	for w in words {
		for want in wanted {
			switch match {
			case .Whole:
				if w == want {
					return true
				}
			case .Starts:
				if strings.has_prefix(w, want) {
					return true
				}
			case .Holds:
				if strings.contains(w, want) {
					return true
				}
			}
		}
	}
	return false
}

// A limb's helpers, a face's own bones and sockets for things held or
// aimed: never swayed. The retargeter's helper names would not do here: it
// counts "jiggle", "tip" and "end" among them, which strands are named for.
@(private = "file")
never_sways :: proc(name: string) -> bool {
	words := name_words(name)
	if has_word(words, .Holds, "twist", "helper", "ikrule", "corrective") || has_word(words, .Whole, "roll", "ik", "target", "pole", "ulna", "bicep", "elbow", "knee", "glute", "ctrl", "control", "nub") {
		return true
	}
	if has_word(words, .Starts, "eye", "brow", "jaw", "teeth", "tooth", "tongue", "cheek", "nose", "mouth", "pupil", "iris") {
		return true
	}
	if has_word(words, .Whole, "lid", "lids", "lip", "lips", "face", "aim", "attach", "attachment", "socket", "weapon", "camera", "hold", "prop") {
		return true
	}
	return false
}

// What a chain's name says it is; ok false when it says nothing.
@(private = "file")
preset_by_name :: proc(name: string) -> (preset: Sway_Preset, ok: bool) {
	words := name_words(name)
	switch {
	case has_word(words, .Holds, "hair", "ponytail", "pigtail", "twintail", "braid", "ahoge", "fringe", "strand", "beard") || has_word(words, .Starts, "bang"):
		return .Hair, true
	case has_word(words, .Whole, "tail", "tails") || has_word(words, .Starts, "tail"):
		return .Tail, true
	case has_word(words, .Whole, "ear", "ears"):
		return .Ears, true
	case has_word(words, .Holds, "skirt", "dress", "cloak", "coat", "scarf", "ribbon", "sleeve", "tassel", "apron", "tabard", "poncho", "kilt", "veil") || has_word(words, .Whole, "cape", "robe", "cloth", "hood", "flap", "loin"):
		return .Skirt, true
	case has_word(words, .Holds, "breast", "boob", "belly", "tummy", "jiggle", "bounce") || has_word(words, .Whole, "bust", "butt", "chest"):
		return .Bounce, true
	}
	return .Off, false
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

// Finds the chains of a rigged model: the bones that carry skin, play no part
// in the humanoid mapping and hang from it, each run of them in a line one
// chain. Every chain comes with the preset its name or its place suggests;
// those that suggest nothing are listed switched off. Allocates in allocator.
sway_detect :: proc(skeleton: Skeleton, meshes: []Mesh, mapping: Bone_Mapping, allocator := context.allocator) -> (chains: [dynamic]Sway_Chain, height: f32) {
	context.allocator = allocator
	chains = make([dynamic]Sway_Chain)
	n := len(skeleton.bones)
	if n == 0 {
		return
	}
	rig := analyze(skeleton, context.temp_allocator)
	height = max(rig.height, 1e-3)
	role_of := make([]int, n, context.temp_allocator)
	for &r in role_of {
		r = -1
	}
	for bone, role in mapping.bones {
		if bone >= 0 && bone < n {
			role_of[bone] = int(role)
		}
	}
	// The body: every mapped bone and what it hangs from.
	body := make([]bool, n, context.temp_allocator)
	for role, i in role_of {
		if role < 0 {
			continue
		}
		for p := i; p >= 0; p = skeleton.bones[p].parent {
			body[p] = true
		}
	}
	// What each bone hangs from, and whether that is a hand or a foot: fingers
	// and toes a mapping has no role for are still no strands.
	attach := make([]int, n, context.temp_allocator)
	limb_end := make([]bool, n, context.temp_allocator)
	for b, i in skeleton.bones {
		p := b.parent
		attach[i] = body[i] ? i : (p >= 0 ? attach[p] : -1)
		if p >= 0 {
			limb_end[i] = limb_end[p]
			if role := role_of[p]; role >= 0 {
				#partial switch Role(role) {
				case .Hand_L, .Hand_R, .Foot_L, .Foot_R, .Toe_L, .Toe_R:
					limb_end[i] = true
				case:
					limb_end[i] ||= Role(role) > LAST_CORE_ROLE
				}
			}
		}
	}
	// The skin each bone carries, how far from the bone it reaches and where
	// its middle is.
	carries := make([]bool, n, context.temp_allocator)
	reach := make([]f32, n, context.temp_allocator)
	middle := make([][3]f32, n, context.temp_allocator)
	held := make([]f32, n, context.temp_allocator)
	skinned := false
	for m in meshes {
		for joints, v in m.joints {
			if v >= len(m.weights) || v >= len(m.positions) {
				break
			}
			weights := m.weights[v]
			strongest, most := -1, f32(0)
			for k in 0 ..< 4 {
				j := int(joints[k])
				if j >= n || weights[k] <= 0.01 {
					continue
				}
				carries[j] = true
				skinned = true
				if weights[k] > most {
					strongest, most = j, weights[k]
				}
			}
			if strongest >= 0 {
				reach[strongest] = max(reach[strongest], linalg.length(m.positions[v] - rig.position[strongest]))
				middle[strongest] += m.positions[v]
				held[strongest] += 1
			}
		}
	}
	for &c, i in middle {
		c = held[i] > 0 ? c / held[i] : rig.position[i]
	}
	for i := n - 1; i >= 0; i -= 1 {
		if p := skeleton.bones[i].parent; p >= 0 && carries[i] {
			carries[p] = true
		}
	}
	extra := make([]bool, n, context.temp_allocator)
	for b, i in skeleton.bones {
		extra[i] = !body[i] && attach[i] >= 0 && !limb_end[i] && !never_sways(b.name) && (carries[i] || !skinned)
	}
	strands :: proc(rig: Rig, extra: []bool, bone: int) -> (count, last: int) {
		last = -1
		for c in rig.children[bone] {
			if extra[c] {
				count += 1
				last = c
			}
		}
		return
	}
	named := make([dynamic]bool, context.temp_allocator)
	for b, i in skeleton.bones {
		if !extra[i] {
			continue
		}
		if p := b.parent; p >= 0 && extra[p] {
			if count, _ := strands(rig, extra, p); count == 1 {
				// The next bone of its parent's chain.
				continue
			}
		}
		bones := make([dynamic]int)
		for at := i; at >= 0; {
			append(&bones, at)
			count, next := strands(rig, extra, at)
			at = count == 1 ? next : -1
		}
		chain := Sway_Chain {
			name   = b.name,
			bones  = bones[:],
			attach = attach[i],
		}
		// Its last stretch points at the middle of the skin its last bone
		// carries (else on the way the chain came), as far as that skin reaches.
		end := bones[len(bones) - 1]
		way := middle[end] - rig.position[end]
		if linalg.length(way) < height * 0.005 {
			way = rig.position[end] - rig.position[len(bones) > 1 ? bones[len(bones) - 2] : attach[i]]
		}
		chain.tip_way = linalg.length(way) > 1e-6 ? linalg.normalize(way) : -rig.up
		// Twice as far as the middle of that skin, and no further than it reaches.
		chain.tip = reach[end] > 0 ? min(reach[end], max(linalg.length(middle[end] - rig.position[end]) * 2, height * 0.01)) : height * 0.03
		sway_measure(&chain, rig.position)
		preset, by_name := preset_by_name(b.name)
		chain.preset = preset
		if by_name {
			chain.reason = "its name"
		}
		append(&chains, chain)
		append(&named, by_name)
	}
	// A ring of unnamed chains around the hips is a skirt.
	around_hips := 0
	for c, i in chains {
		if !named[i] && len(c.bones) >= 2 && place_of(role_of[c.attach]) == .Hips {
			around_hips += 1
		}
	}
	for &c, i in chains {
		if !named[i] {
			first, last := rig.position[c.bones[0]], rig.position[c.bones[len(c.bones) - 1]]
			run := last - first
			back := linalg.length(run) > 0 && linalg.dot(linalg.normalize(run), rig.forward) < -0.3
			switch place_of(role_of[c.attach]) {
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
		sway_set_preset(&c, c.preset, height)
	}
	// How thick each strand is: how far, on average, the skin a bone carries
	// most lies from the bone's own stretch.
	owner := make([]int, n, context.temp_allocator)
	place := make([]int, n, context.temp_allocator)
	for &o in owner {
		o = -1
	}
	for c, ci in chains {
		for b, k in c.bones {
			owner[b], place[b] = ci, k
		}
	}
	away := make([]f32, n, context.temp_allocator)
	slice_fill(held, 0)
	for m in meshes {
		for joints, v in m.joints {
			if v >= len(m.weights) || v >= len(m.positions) {
				break
			}
			weights := m.weights[v]
			strongest, most := -1, f32(0)
			for k in 0 ..< 4 {
				if j := int(joints[k]); j < n && weights[k] > most {
					strongest, most = j, weights[k]
				}
			}
			if strongest < 0 || owner[strongest] < 0 {
				continue
			}
			c := chains[owner[strongest]]
			k := place[strongest]
			a := rig.position[strongest]
			b := k + 1 < len(c.bones) ? rig.position[c.bones[k + 1]] : a + c.tip_way * c.tip
			ab := b - a
			along := linalg.dot(ab, ab) > 0 ? clamp(linalg.dot(m.positions[v] - a, ab) / linalg.dot(ab, ab), 0, 1) : 0
			away[strongest] += linalg.length(m.positions[v] - (a + ab * along))
			held[strongest] += 1
		}
	}
	for &c in chains {
		c.radii = make([]f32, len(c.bones))
		for b, k in c.bones {
			radius := held[b] > 0 ? away[b] / held[b] : sway_default_radius(c.length / f32(len(c.bones)))
			c.radii[k] = clamp(radius, height * 0.004, height * 0.05)
		}
	}
	return
}

@(private = "file")
slice_fill :: proc(values: []f32, value: f32) {
	for &v in values {
		v = value
	}
}
