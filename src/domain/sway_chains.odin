package domain

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strconv"
import "core:strings"

import "../formats/model"
import "../formats/vmdl"

// Sway's chains: measuring them, making and reshaping them by hand, reading
// the ones a model already has and writing them as ModelDoc's nodes.

// Where each bone is at rest, in model space.
@(private)
sway_rest_positions :: proc(skeleton: Skeleton) -> [][3]f32 {
	n := len(skeleton.bones)
	world := make([]Transform, n, context.temp_allocator)
	model.rest_world(skeleton, world)
	position := make([][3]f32, n, context.temp_allocator)
	for w, i in world {
		position[i] = w.translation
	}
	return position
}

// A chain's length: along its bones, then its last stretch.
@(private)
sway_measure :: proc(chain: ^Sway_Chain, position: [][3]f32) {
	chain.length = chain.tip
	for b, k in chain.bones[1:] {
		chain.length += linalg.length(position[b] - position[chain.bones[k]])
	}
}

// How thick a strand is taken to be when no skin says: a quarter of a
// stretch of it.
@(private)
sway_default_radius :: proc(stretch: f32) -> f32 {
	return max(stretch * 0.25, 1e-3)
}

// A bone by the name s&box compiles it to, -1 for none.
@(private)
sway_bone_named :: proc(skeleton: Skeleton, name: string) -> int {
	for b, i in skeleton.bones {
		if strings.equal_fold(vmdl.bone_name(b.name, context.temp_allocator), name) || strings.equal_fold(b.name, name) {
			return i
		}
	}
	return -1
}

// A chain made by hand: bone and the bones in a line below it, up to a fork
// or a bone a chain already has. ok is false when bone is taken.
sway_chain_from :: proc(skeleton: Skeleton, chains: []Sway_Chain, bone: int, allocator := context.allocator) -> (chain: Sway_Chain, ok: bool) {
	context.allocator = allocator
	n := len(skeleton.bones)
	if bone < 0 || bone >= n {
		return
	}
	taken := make([]bool, n, context.temp_allocator)
	for c in chains {
		for b in c.bones {
			taken[b] = true
		}
	}
	if taken[bone] {
		return
	}
	position := sway_rest_positions(skeleton)
	bones := make([dynamic]int)
	for at := bone; at >= 0; {
		append(&bones, at)
		next, count := -1, 0
		for b, i in skeleton.bones {
			if b.parent == at {
				next = i
				count += 1
			}
		}
		at = count == 1 && !taken[next] ? next : -1
	}
	chain = {
		name   = skeleton.bones[bone].name,
		bones  = bones[:],
		attach = skeleton.bones[bone].parent,
		edited = true,
		reason = "added by hand",
	}
	// Its last stretch runs on the way the chain came, as long as the bone
	// before it (its own bone, for a lone one).
	end := bones[len(bones) - 1]
	before := len(bones) > 1 ? bones[len(bones) - 2] : chain.attach
	way := before >= 0 ? position[end] - position[before] : [3]f32{}
	chain.tip = linalg.length(way)
	if chain.tip < 1e-4 {
		chain.tip, way = 1, {0, 0, -1}
	}
	chain.tip_way = linalg.normalize(way)
	sway_measure(&chain, position)
	chain.radii = make([]f32, len(bones))
	for &r in chain.radii {
		r = sway_default_radius(chain.length / f32(len(bones)))
	}
	return chain, true
}

// Cuts a chain in two before its bone at `at` (1 or more); the new chain
// follows it and starts with the same settings.
sway_split :: proc(chains: ^[dynamic]Sway_Chain, skeleton: Skeleton, index, at: int) -> bool {
	if index < 0 || index >= len(chains) || at < 1 || at >= len(chains[index].bones) {
		return false
	}
	position := sway_rest_positions(skeleton)
	whole := chains[index]
	head, rest := whole, whole
	head.bones, rest.bones = whole.bones[:at], whole.bones[at:]
	head.radii, rest.radii = whole.radii[:at], whole.radii[at:]
	rest.name = skeleton.bones[rest.bones[0]].name
	rest.label = ""
	rest.attach = whole.bones[at - 1]
	// The first part ends where the second starts; the second keeps the tip.
	gap := position[whole.bones[at]] - position[whole.bones[at - 1]]
	head.tip = linalg.length(gap)
	if head.tip > 1e-6 {
		head.tip_way = gap / head.tip
	}
	sway_measure(&head, position)
	sway_measure(&rest, position)
	head.edited, rest.edited = true, true
	chains[index] = head
	inject_at(chains, index + 1, rest)
	return true
}

// The chain that continues this one: the one whose first bone hangs from this
// one's last; -1 for none.
sway_continuation :: proc(chains: []Sway_Chain, skeleton: Skeleton, index: int) -> int {
	if index < 0 || index >= len(chains) {
		return -1
	}
	end := chains[index].bones[len(chains[index].bones) - 1]
	for c, other in chains {
		if other != index && skeleton.bones[c.bones[0]].parent == end {
			return other
		}
	}
	return -1
}

// Joins a chain to the one that continues it. The joined chain keeps this
// one's settings.
sway_merge :: proc(chains: ^[dynamic]Sway_Chain, skeleton: Skeleton, index: int, allocator := context.allocator) -> bool {
	other := sway_continuation(chains[:], skeleton, index)
	if other < 0 {
		return false
	}
	head, tail := chains[index], chains[other]
	bones := make([]int, len(head.bones) + len(tail.bones), allocator)
	copy(bones, head.bones)
	copy(bones[len(head.bones):], tail.bones)
	radii := make([]f32, len(bones), allocator)
	copy(radii, head.radii)
	copy(radii[len(head.radii):], tail.radii)
	joined := &chains[index]
	joined.bones, joined.radii = bones, radii
	joined.tip, joined.tip_way = tail.tip, tail.tip_way
	sway_measure(joined, sway_rest_positions(skeleton))
	joined.edited = true
	ordered_remove(chains, other)
	return true
}

// Detection's chains again, keeping those set by hand: a fresh chain sharing
// a bone with one of them gives way.
sway_redetect :: proc(kept: []Sway_Chain, fresh: [dynamic]Sway_Chain, bone_count: int) -> [dynamic]Sway_Chain {
	out := fresh
	taken := make([]bool, bone_count, context.temp_allocator)
	any := false
	for c in kept {
		if c.edited {
			any = true
			for b in c.bones {
				taken[b] = true
			}
		}
	}
	if !any {
		return out
	}
	for i := len(out) - 1; i >= 0; i -= 1 {
		for b in out[i].bones {
			if taken[b] {
				ordered_remove(&out, i)
				break
			}
		}
	}
	for c in kept {
		if c.edited {
			append(&out, c)
		}
	}
	return out
}

@(private)
sway_close :: proc(a, b: f32) -> bool {
	return abs(a - b) <= 0.01 * max(abs(a), abs(b), 1)
}

@(private)
sway_same :: proc(a, b: Sway_Settings) -> bool {
	return a.on == b.on && sway_close(a.stiffness, b.stiffness) && sway_close(a.damping, b.damping)
}

// How much softer the bone at place of count is than the chain's first.
@(private)
sway_taper :: proc(place, count: int) -> f32 {
	return count > 1 ? 1 - SWAY_TAPER * f32(place) / f32(count - 1) : 1
}

// Cuts a chain so that its bone at `place` is a chain of its own, and says
// where that chain is in the list: what a single bone is switched off by.
sway_isolate :: proc(chains: ^[dynamic]Sway_Chain, skeleton: Skeleton, index, place: int) -> int {
	if index < 0 || index >= len(chains) || place < 0 || place >= len(chains[index].bones) {
		return -1
	}
	at := index
	if place > 0 && sway_split(chains, skeleton, index, place) {
		at = index + 1
	}
	if len(chains[at].bones) > 1 {
		sway_split(chains, skeleton, at, 1)
	}
	return at
}

// What a chain is called on screen: the user's name for it, else its bone's.
sway_title :: proc(c: Sway_Chain) -> string {
	return c.label != "" ? c.label : c.name
}

// The name of a chain's folder in the model: its title, and its colour when
// the user gave it one ("Left ear [#E0943A]").
sway_folder_name :: proc(c: Sway_Chain, allocator := context.allocator) -> string {
	if c.tinted {
		return fmt.aprintf("%s [#%02X%02X%02X]", sway_title(c), c.tint.r, c.tint.g, c.tint.b, allocator = allocator)
	}
	return strings.clone(sway_title(c), allocator)
}

// A folder's name taken apart again.
sway_folder_parse :: proc(name: string) -> (title: string, tint: [3]u8, tinted: bool) {
	title = name
	open := strings.last_index(name, " [#")
	if open < 0 || !strings.has_suffix(name, "]") || len(name) - open != 10 {
		return
	}
	value, ok := strconv.parse_u64_of_base(name[open + 3:len(name) - 1], 16)
	if !ok {
		return
	}
	return name[:open], {u8(value >> 16), u8(value >> 8), u8(value)}, true
}

// Makes the chains what a model's own loose-bone nodes say. Each of the
// nodes' folders is one chain as it was written: a found chain is cut where
// its bones change folder, a part with a folder takes that folder's settings,
// name and colour, a part without one is switched off, and a swayed bone no
// chain has becomes one. node_scale is the model's units per mesh-file unit.
sway_apply_existing :: proc(chains: ^[dynamic]Sway_Chain, sway: vmdl.Sway, skeleton: Skeleton, height, node_scale: f32, allocator := context.allocator) {
	context.allocator = allocator
	n := len(skeleton.bones)
	scale := node_scale > 0 ? node_scale : 1
	// Each swayed bone's folder, and its body's thickness.
	group := make([]int, n, context.temp_allocator)
	radius := make([]f32, n, context.temp_allocator)
	for &g in group {
		g = -1
	}
	for g, gi in sway.groups {
		for j in g.joints {
			if i := sway_bone_named(skeleton, j.child); i >= 0 && j.soft {
				group[i] = gi
			}
		}
		for s in g.shapes {
			if i := sway_bone_named(skeleton, s.bone); i >= 0 {
				radius[i] = s.radius * scale
			}
		}
	}
	// What a folder's chain was set to: its first bone's joint has the
	// stiffness as set (the bones after it are softer by the taper).
	adopt :: proc(c: ^Sway_Chain, sway: vmdl.Sway, group: []int, radius: []f32, height: f32) {
		for b, k in c.bones {
			if radius[b] > 0 {
				c.radii[k] = radius[b]
			}
		}
		c.edited = true
		c.settings, c.custom = {}, false
		gi := group[c.bones[0]]
		if gi < 0 {
			return
		}
		g := sway.groups[gi]
		first := vmdl.bone_name(c.name)
		for j in g.joints {
			if j.soft && j.child == first {
				c.settings = {on = true, stiffness = math.round(j.angular_frequency * 100) / 100, damping = j.angular_damping}
			}
		}
		if !c.settings.on {
			return
		}
		c.custom = !sway_same(c.settings, sway_preset_settings(c.preset, c.length, height))
		title, tint, tinted := sway_folder_parse(g.name)
		c.label = strings.equal_fold(title, c.name) ? "" : strings.clone(title)
		c.tint, c.tinted = tint, tinted
	}
	covered := make([]bool, n, context.temp_allocator)
	for at := 0; at < len(chains); at += 1 {
		c := &chains[at]
		// Where the nodes' own chain ends.
		for b, k in c.bones[1:] {
			if group[b] != group[c.bones[0]] {
				if sway_split(chains, skeleton, at, k + 1) {
					c = &chains[at]
				}
				break
			}
		}
		for b in c.bones {
			covered[b] = true
		}
		adopt(c, sway, group, radius, height)
	}
	// Swayed bones outside every chain: added by hand before.
	for i in 0 ..< n {
		if covered[i] || group[i] < 0 {
			continue
		}
		chain, ok := sway_chain_from(skeleton, chains[:], i)
		if !ok {
			continue
		}
		// Only as far down as its folder goes.
		keep := 1
		for b, k in chain.bones[1:] {
			if group[b] != group[i] {
				break
			}
			keep = k + 2
		}
		if keep < len(chain.bones) {
			position := sway_rest_positions(skeleton)
			gap := position[chain.bones[keep]] - position[chain.bones[keep - 1]]
			chain.bones, chain.radii = chain.bones[:keep], chain.radii[:keep]
			chain.tip = linalg.length(gap)
			if chain.tip > 1e-6 {
				chain.tip_way = gap / chain.tip
			}
			sway_measure(&chain, position)
		}
		chain.preset, chain.reason = .Hair, "set in the model"
		adopt(&chain, sway, group, radius, height)
		chain.custom = chain.settings.on
		for b in chain.bones {
			covered[b] = true
		}
		append(chains, chain)
	}
}

// The chains as ModelDoc's nodes, in the mesh file's units (model units
// divided by node_scale): a capsule on each bone of a swayed chain and a soft
// weld to the body before it, softer towards the chain's end, in a folder
// under the chain's name. A chain's first bone is held to the bone it hangs
// from; bodies names the bones with a body besides (a ragdoll's). A bone it
// hangs from without one gets a small body of the tool's own: it follows the
// animation, and a stiff weld to the nearest body above it (the stiffest
// spring s&box's own hair uses) has a ragdoll carry it. A bone switched off
// inside a chain is held that way too.
sway_modeldoc :: proc(chains: []Sway_Chain, skeleton: Skeleton, height, node_scale: f32, bodies: []string, allocator := context.allocator) -> (out: vmdl.Sway) {
	context.allocator = allocator
	n := len(skeleton.bones)
	world := make([]Transform, n, context.temp_allocator)
	model.rest_world(skeleton, world)
	k := node_scale > 0 ? 1 / node_scale : 1
	has_body := make([]bool, n, context.temp_allocator)
	for name in bodies {
		if i := sway_bone_named(skeleton, name); i >= 0 {
			has_body[i] = true
		}
	}
	// A swayed bone has a body too: a chain cut in two hangs its second part
	// from the first's last bone.
	for c in chains {
		if c.settings.on && c.attach >= 0 {
			for b in c.bones {
				has_body[b] = true
			}
		}
	}
	anchors := make([dynamic]vmdl.Physics_Shape)
	anchor_joints := make([dynamic]vmdl.Physics_Joint)
	groups := make([dynamic]vmdl.Sway_Group)
	for c in chains {
		if !c.settings.on || c.attach < 0 {
			continue
		}
		shapes := make([dynamic]vmdl.Physics_Shape, 0, len(c.bones))
		joints := make([dynamic]vmdl.Physics_Joint, 0, len(c.bones))
		above := c.attach
		if !has_body[above] {
			held := -1
			for p := skeleton.bones[above].parent; p >= 0 && held < 0; p = skeleton.bones[p].parent {
				if has_body[p] {
					held = p
				}
			}
			has_body[above] = true
			append(&anchors, vmdl.Physics_Shape {
				class  = .Sphere,
				bone   = vmdl.bone_name(skeleton.bones[above].name),
				radius = height * 0.03 * k,
			})
			if held >= 0 {
				append(&anchor_joints, vmdl.Physics_Joint {
					class             = .Weld,
					parent            = vmdl.bone_name(skeleton.bones[held].name),
					child             = vmdl.bone_name(skeleton.bones[above].name),
					origin            = bone_local(world[held], world[above].translation) * k,
					soft              = true,
					linear_frequency  = vmdl.SWAY_LINEAR_FREQUENCY,
					linear_damping    = vmdl.SWAY_LINEAR_DAMPING,
					angular_frequency = vmdl.SWAY_STIFF_FREQUENCY,
					angular_damping   = vmdl.SWAY_STIFF_DAMPING,
				})
			}
		}
		count := len(c.bones)
		for b, i in c.bones {
			frame := world[b]
			far := i + 1 < count ? world[c.bones[i + 1]].translation : frame.translation + c.tip_way * c.tip
			name := vmdl.bone_name(skeleton.bones[b].name)
			shape := vmdl.Physics_Shape {
				class  = .Capsule,
				bone   = name,
				radius = max(c.radii[i], height * 0.004) * k,
				point1 = bone_local(frame, far) * k,
			}
			if linalg.length(shape.point1) < 1e-4 {
				shape.class = .Sphere
			}
			append(&shapes, shape)
			append(&joints, vmdl.Physics_Joint {
				class             = .Weld,
				parent            = vmdl.bone_name(skeleton.bones[above].name),
				child             = name,
				origin            = bone_local(world[above], frame.translation) * k,
				soft              = true,
				linear_frequency  = vmdl.SWAY_LINEAR_FREQUENCY,
				linear_damping    = vmdl.SWAY_LINEAR_DAMPING,
				angular_frequency = c.settings.stiffness * sway_taper(i, count),
				angular_damping   = c.settings.damping,
			})
			above = b
		}
		append(&groups, vmdl.Sway_Group{sway_folder_name(c), shapes[:], joints[:]})
	}
	return {anchors = anchors[:], anchor_joints = anchor_joints[:], groups = groups[:]}
}

// How many chains sway, and how many bones that is.
sway_counts :: proc(chains: []Sway_Chain) -> (swayed, bones: int) {
	for c in chains {
		if c.settings.on {
			swayed += 1
			bones += len(c.bones)
		}
	}
	return
}
