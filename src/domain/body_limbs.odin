package domain

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

// A body's limbs under plain names ("front-left leg", "claw-1-right",
// "tail"), read off its profile: what the ragdoll gives joints that suit
// them, Gibs cuts at and calls its parts by, and a game finds in
// NAME.limbs.json. No animal is known here; what is found can be corrected.

Limb_Kind :: enum u8 {
	Head,
	Arm,
	Leg,
	Wing,
	Antenna,
	Tail,
	Other,
}

LIMB_KIND_NAMES := [Limb_Kind]string {
	.Head    = "head",
	.Arm     = "arm",
	.Leg     = "leg",
	.Wing    = "wing",
	.Antenna = "antenna",
	.Tail    = "tail",
	.Other   = "other",
}

limb_kind_named :: proc(name: string) -> (kind: Limb_Kind, ok: bool) {
	for n, k in LIMB_KIND_NAMES {
		if strings.equal_fold(n, name) {
			return k, true
		}
	}
	return
}

// What a user says of the limb a bone is on: its name ("" to leave it) and
// what it is. A bone that is on no limb's way to its end starts a new one.
Limb_Said :: struct {
	bone: string,
	name: string,
	kind: Maybe(Limb_Kind),
}

// A part of a limb that closes on another: a pincer's finger.
Limb_Grip :: struct {
	bone: int,
	// The point it closes on, in model space.
	on:   [3]f32,
}

Named_Limb :: struct {
	name:    string,
	kind:    Limb_Kind,
	side:    Side,
	// The name is the user's own.
	said:    bool,
	// It ends in branches that close on each other and it does not stand.
	claw:    bool,
	stands:  bool,
	// From where it leaves the body to its end.
	chain:   []int,
	// Every bone that moves with it, but for limbs that hang from it.
	bones:   []int,
	// Bones of it that hang from elsewhere in the skeleton, as feet do that an
	// animator moves by themselves.
	adopted: []int,
	grips:   []Limb_Grip,
	// Along its bones and on to the end of its skin, in model units.
	length:  f32,
}

// How near its last bone's line a loose bone has to lie to be the limb's, and
// how short a chain that is no leg, arm, wing or tail has to be to be none:
// shares of the body's height.
@(private = "file")
LIMB_NEAR :: f32(.15)
@(private = "file")
LIMB_LEAST_OTHER :: f32(.2)

// The skin as the limbs need it: each point and the bone that moves it most.
@(private = "file")
Limb_Skin :: struct {
	points: [dynamic][3]f32,
	bone:   [dynamic]int,
	// Points on each bone and on all below it.
	under:  []int,
}

body_limbs :: proc(skeleton: Skeleton, meshes: []Mesh, profile: Body_Profile, mapping: Bone_Mapping, said: []Limb_Said, allocator := context.allocator) -> (limbs: []Named_Limb, error: string) {
	n := len(skeleton.bones)
	if n == 0 {
		return
	}
	context.allocator = context.temp_allocator
	rig := analyze(skeleton, context.temp_allocator, profile.up, profile.left)
	height := max(profile.height, 1e-6)
	skin := limb_skin(skeleton, meshes)
	bare := len(skin.points) == 0

	Found :: struct {
		limb: Named_Limb,
		// As the profile has it: "left", "front-left", "leg-2-right".
		slot: string,
	}
	found := make([dynamic]Found)
	in_trunk := make([]bool, n)
	trunk := make([dynamic]int)
	for segment in profile.trunk {
		for b in segment.bones {
			in_trunk[b] = true
			append(&trunk, b)
		}
	}

	head := -1
	if m := mapping.bones[.Head]; m >= 0 && in_trunk[m] {
		head = m
	} else if len(trunk) >= 2 {
		// The trunk runs from the hips to the head, so its end is one unless a
		// leg or an arm still leaves it there.
		head = trunk[len(trunk) - 1]
		for limb in profile.limbs {
			if (limb.role == .Leg || limb.role == .Arm) && anim_below(skeleton, limb.chain.bones[0], head) {
				head = -1
				break
			}
		}
	}

	for limb in profile.limbs {
		chain := limb.chain.bones
		kind: Limb_Kind
		switch limb.role {
		case .Leg:
			kind = .Leg
		case .Arm:
			kind = .Arm
		case .Wing:
			kind = .Wing
		case .Tail:
			kind = .Tail
		case .Antenna:
			kind = .Antenna
		case .Other:
			kind = .Other
		}
		// A person's arm and leg begin at the shoulder and the hip: a
		// collarbone is the body's.
		for role in ([?]Role{.Upper_Arm_L, .Upper_Arm_R, .Thigh_L, .Thigh_R}) {
			if k, has := slice.linear_search(chain, mapping.bones[role]); has && profile.kind == .Humanoid {
				chain = chain[k:]
			}
		}
		// Bones the other limbs or the trunk hang from are the body's, and a
		// tail begins where its bones are called one.
		first := 0
		for b, k in chain {
			if kind == .Tail && read_name(skeleton.bones[b].name).kind == .Tail {
				first = k
				break
			}
			for other in profile.limbs {
				root := other.chain.bones[0]
				if other.role != .Other && root != limb.chain.bones[0] && anim_below(skeleton, root, b) {
					first = k + 1
				}
			}
			for t in trunk {
				if anim_below(skeleton, t, b) {
					first = k + 1
				}
			}
		}
		chain = chain[min(first, len(chain)):]
		if len(chain) == 0 || !bare && skin.under[chain[0]] == 0 {
			continue
		}
		if kind == .Other {
			#partial switch read_name(skeleton.bones[chain[0]].name).kind {
			case .Hips, .Spine, .Neck, .Clavicle, .Jaw, .Ear, .Hair:
				continue
			}
			// A head the trunk missed is one; jaws, ears and hair are the head's.
			of := -1
			for b in chain {
				if read_name(skeleton.bones[b].name).kind == .Head {
					of = b
					break
				}
			}
			switch {
			case of >= 0 && head < 0:
				head = of
				continue
			case of >= 0, head >= 0 && anim_below(skeleton, chain[0], head), profile.kind == .Humanoid:
				continue
			}
			if limb_length(rig, skin, chain) < LIMB_LEAST_OTHER * height {
				continue
			}
		}
		entry := Found{{kind = kind, chain = chain, stands = kind == .Leg && limb.contact_bone >= 0}, limb.slot}
		append(&found, entry)
	}
	if head >= 0 && (bare || skin.under[head] > 0) {
		append(&found, Found{limb = {kind = .Head, chain = slice.clone([]int{head})}})
	}

	// What the user says of limbs that were not found starts new ones.
	for word in said {
		bone := -1
		for b, i in skeleton.bones {
			if strings.equal_fold(b.name, word.bone) {
				bone = i
			}
		}
		if bone < 0 {
			return nil, fmt.aprintf("there is no bone %s to name a limb by", word.bone, allocator = allocator)
		}
		known := false
		for f in found {
			known ||= slice.contains(f.limb.chain, bone)
		}
		if !known {
			append(&found, Found{limb = {kind = word.kind.? or_else .Other, chain = limb_chain(rig, bone), side = side_of(rig, bone)}})
		}
	}

	// Each bone's limb: the one that begins nearest above it.
	of := make([]int, n)
	for &o, b in of {
		o = -1
		for at := b; at >= 0 && o < 0; at = skeleton.bones[at].parent {
			for f, i in found {
				if f.limb.chain[0] == at {
					o = i
				}
			}
		}
	}
	// A bone with skin that hangs from the root beside the body but lies at a
	// limb's end is its foot or hand.
	carries := make([]bool, n)
	for b in trunk {
		for at := b; at >= 0; at = skeleton.bones[at].parent {
			carries[at] = true
		}
	}
	for f in found {
		for at := skeleton.bones[f.limb.chain[0]].parent; at >= 0; at = skeleton.bones[at].parent {
			carries[at] = true
		}
	}
	for b in 0 ..< n {
		parent := skeleton.bones[b].parent
		if of[b] >= 0 || carries[b] || skin.under[b] == 0 || parent >= 0 && !carries[parent] || is_central(rig, b) {
			continue
		}
		best, nearest := -1, LIMB_NEAR * height
		for f, i in found {
			if f.limb.kind != .Leg && f.limb.kind != .Arm || len(f.limb.chain) < 2 || len(f.limb.adopted) > 0 {
				continue
			}
			end := rig.position[f.limb.chain[len(f.limb.chain) - 1]]
			on := 2 * end - rig.position[f.limb.chain[len(f.limb.chain) - 2]]
			if linalg.dot(rig.position[b] - end, on - end) < .25 * linalg.length2(on - end) {
				continue
			}
			if d := ragdoll_segment_distance(rig.position[b], end, on); d < nearest {
				best, nearest = i, d
			}
		}
		if best < 0 {
			continue
		}
		limb := &found[best].limb
		limb.adopted = slice.clone([]int{b})
		limb.chain = slice.concatenate([][]int{limb.chain, limb.adopted})
		for c in b ..< n {
			if anim_below(skeleton, c, b) {
				of[c] = best
			}
		}
	}

	for &f, i in found {
		limb := &f.limb
		bones := make([dynamic]int)
		append(&bones, limb.chain[0])
		for o, b in of {
			if o == i && b != limb.chain[0] {
				append(&bones, b)
			}
		}
		limb.bones = bones[:]
		limb.length = limb_length(rig, skin, limb.chain)
		switch {
		case strings.has_suffix(f.slot, "left"):
			limb.side = .Left
		case strings.has_suffix(f.slot, "right"):
			limb.side = .Right
		}
		// A person's hand is a hand however few its fingers.
		// A wing has more fingers than two, or is called one.
		winged := false
		for b in limb.chain {
			winged ||= read_name(skeleton.bones[b].name).kind == .Wing
		}
		if !limb.stands && profile.kind != .Humanoid && (limb.kind == .Arm || limb.kind == .Wing && !winged || limb.kind == .Other && limb.side != .None) {
			if grips := limb_grips(rig, skin, limb^); len(grips) > 0 && (limb.kind != .Wing || len(grips) == 2) {
				limb.kind, limb.claw, limb.grips = .Arm, true, grips
			}
		}
		limb.name = limb_plain_name(skeleton, limb^, f.slot)
	}
	for f, i in found {
		for other in found[:i] {
			if f.limb.name == other.limb.name {
				found[i].limb.name = fmt.tprintf("%s-%d", f.limb.name, i + 1)
			}
		}
	}

	for word in said {
		for &f in found {
			for b in f.limb.chain {
				if !strings.equal_fold(skeleton.bones[b].name, word.bone) {
					continue
				}
				if word.name != "" && word.name != f.limb.name {
					f.limb.name, f.limb.said = word.name, true
				}
				if kind, has := word.kind.?; has && kind != f.limb.kind {
					f.limb.kind = kind
				}
			}
		}
	}
	for f, i in found {
		for other in found[:i] {
			if strings.equal_fold(f.limb.name, other.limb.name) {
				return nil, fmt.aprintf("two limbs are called %s: %s and %s", f.limb.name, skeleton.bones[other.limb.chain[0]].name, skeleton.bones[f.limb.chain[0]].name, allocator = allocator)
			}
		}
	}

	// Heads first, then by what they are, front to back and left to right.
	before :: proc(rig: Rig, a, b: Named_Limb) -> bool {
		if a.kind != b.kind {
			return a.kind < b.kind
		}
		ahead := linalg.dot(rig.position[a.chain[0]] - rig.position[b.chain[0]], rig.forward)
		if abs(ahead) > .02 * rig.height {
			return ahead > 0
		}
		if a.side != b.side {
			return a.side < b.side
		}
		return a.chain[0] < b.chain[0]
	}
	for i in 1 ..< len(found) {
		for k := i; k > 0 && before(rig, found[k].limb, found[k - 1].limb); k -= 1 {
			found[k], found[k - 1] = found[k - 1], found[k]
		}
	}
	limbs = make([]Named_Limb, len(found), allocator)
	for f, i in found {
		limbs[i] = f.limb
		limbs[i].name = strings.clone(f.limb.name, allocator)
		limbs[i].chain = slice.clone(f.limb.chain, allocator)
		limbs[i].bones = slice.clone(f.limb.bones, allocator)
		limbs[i].adopted = slice.clone(f.limb.adopted, allocator)
		limbs[i].grips = slice.clone(f.limb.grips, allocator)
	}
	return
}

// Each bone's parent, with the bones a limb took in hung from its end.
limb_parents :: proc(skeleton: Skeleton, limbs: []Named_Limb, allocator := context.temp_allocator) -> []int {
	parents := make([]int, len(skeleton.bones), allocator)
	for b, i in skeleton.bones {
		parents[i] = b.parent
	}
	for limb in limbs {
		for b in limb.adopted {
			at, _ := slice.linear_search(limb.chain, b)
			parents[b] = limb.chain[at - 1]
		}
	}
	return parents
}

// The limb a bone is on, -1 for the body itself.
limb_of_bone :: proc(limbs: []Named_Limb, bone: int) -> int {
	for limb, i in limbs {
		if slice.contains(limb.bones, bone) {
			return i
		}
	}
	return -1
}

@(private = "file")
limb_skin :: proc(skeleton: Skeleton, meshes: []Mesh) -> (skin: Limb_Skin) {
	n := len(skeleton.bones)
	skin.under = make([]int, n)
	for m in meshes {
		if len(m.joints) != len(m.positions) || len(m.weights) != len(m.positions) {
			continue
		}
		for p, v in m.positions {
			bone, most := -1, f32(0)
			for w, k in m.weights[v] {
				if j := int(m.joints[v][k]); w > most && j < n {
					bone, most = j, w
				}
			}
			if bone < 0 {
				continue
			}
			append(&skin.points, p)
			append(&skin.bone, bone)
			skin.under[bone] += 1
		}
	}
	for i := n - 1; i >= 0; i -= 1 {
		if parent := skeleton.bones[i].parent; parent >= 0 {
			skin.under[parent] += skin.under[i]
		}
	}
	return
}

// The skin farthest from a point among what hangs on a bone, or is the bone's
// alone; the point itself without any.
@(private = "file")
limb_far :: proc(rig: Rig, skin: Limb_Skin, bone: int, from: [3]f32, alone := false) -> (far: [3]f32, reach: f32) {
	far = from
	for p, i in skin.points {
		if d := linalg.length(p - from); d > reach && (alone ? skin.bone[i] == bone : anim_below(rig.skeleton, skin.bone[i], bone)) {
			far, reach = p, d
		}
	}
	return
}

@(private = "file")
limb_length :: proc(rig: Rig, skin: Limb_Skin, chain: []int) -> f32 {
	end := chain[len(chain) - 1]
	_, tip := limb_far(rig, skin, end, rig.position[end])
	return chain_length(rig, chain) + tip
}

// How alike two branches have to be in length, how wide they may stand open
// and how far along the limb they begin, to close on each other.
@(private = "file")
GRIP_SHARE :: f32(.35)
@(private = "file")
GRIP_OPEN :: f32(110)
@(private = "file")
GRIP_PAST :: f32(.35)

// The branches at a limb's end that close on each other: bones of one bone,
// or one on a hand whose own skin goes on beside it.
@(private = "file")
limb_grips :: proc(rig: Rig, skin: Limb_Skin, limb: Named_Limb) -> []Limb_Grip {
	total, along := limb.length, chain_length(rig, limb.chain)
	for k := len(limb.chain) - 1; k >= 0; k -= 1 {
		b := limb.chain[k]
		if k < len(limb.chain) - 1 {
			along -= linalg.length(rig.position[limb.chain[k + 1]] - rig.position[b])
		}
		if along < GRIP_PAST * total {
			break
		}
		Branch :: struct {
			bone:  int,
			tip:   [3]f32,
			reach: f32,
		}
		branches := make([dynamic]Branch)
		longest: f32
		for c in rig.children[b] {
			if rig.names[c].helper || skin.under[c] == 0 {
				continue
			}
			tip, reach := limb_far(rig, skin, c, rig.position[c])
			append(&branches, Branch{c, tip, reach})
			longest = max(longest, reach)
		}
		if len(branches) == 1 && rig.count[branches[0].bone] <= 3 {
			// The hand's own skin beside its one finger, if it goes on past the
			// finger's joint about as far as the finger does.
			c := branches[0]
			way := linalg.normalize0(c.tip - rig.position[c.bone])
			own: Branch
			for p, i in skin.points {
				if past := linalg.dot(p - rig.position[c.bone], way); skin.bone[i] == b && past > own.reach {
					own = {-1, p, past}
				}
			}
			if own.reach > .6 * c.reach {
				append(&branches, own)
			}
		}
		grips := make([dynamic]Limb_Grip)
		for a, i in branches {
			if a.bone < 0 || a.reach < GRIP_SHARE * longest {
				continue
			}
			on: [3]f32
			others := 0
			for other, j in branches {
				if i == j || other.reach < GRIP_SHARE * longest {
					continue
				}
				from := rig.position[b]
				apart := math.acos(clamp(linalg.dot(linalg.normalize0(a.tip - from), linalg.normalize0(other.tip - from)), -1, 1)) * math.DEG_PER_RAD
				if apart <= GRIP_OPEN {
					on += other.tip
					others += 1
				}
			}
			if others > 0 {
				append(&grips, Limb_Grip{a.bone, on / f32(others)})
			}
		}
		if len(grips) > 0 {
			return grips[:]
		}
	}
	return nil
}

// "front-left leg", "leg-2-right", "left claw", "wing-right", "tail"; what is
// none of these goes by its bone.
@(private = "file")
limb_plain_name :: proc(skeleton: Skeleton, limb: Named_Limb, slot: string) -> string {
	word := limb.claw ? "claw" : LIMB_KIND_NAMES[limb.kind]
	place := slot
	// Three pairs and more are numbered under the profile's own word for them.
	for role in Limb_Role {
		if rest := strings.trim_prefix(slot, strings.concatenate({limb_role_name(role), "-"})); rest != slot {
			return strings.concatenate({word, "-", rest})
		}
	}
	if slot == "tail" || slot == "center" {
		place = ""
	}
	if place == "" {
		#partial switch limb.side {
		case .Left:
			place = "left"
		case .Right:
			place = "right"
		}
	}
	switch {
	case limb.kind == .Other:
		return skeleton.bones[limb.chain[0]].name
	case place == "":
		return word
	case limb.kind == .Leg || limb.kind == .Arm:
		return strings.concatenate({place, " ", word})
	}
	return strings.concatenate({word, "-", place})
}
