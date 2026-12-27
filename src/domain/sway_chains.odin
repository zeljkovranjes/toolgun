package domain

import "core:fmt"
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

// Both the original name and the one s&box compiles it to. Build once
// rather than allocating every name again for each shape and joint.
@(private)
sway_bone_index :: proc(skeleton: Skeleton) -> map[string]int {
	names := make(map[string]int, len(skeleton.bones), context.temp_allocator)
	for b, i in skeleton.bones {
		name := strings.to_lower(b.name, context.temp_allocator)
		names[name] = i
		names[vmdl.bone_name(name, context.temp_allocator)] = i
	}
	return names
}

// A chain made by hand: bone and the bones in a line below it, up to a fork
// or a bone a chain already has. A root has no anchor. Never include
// controls in the physics chain, even on a hand-picked branch.
sway_chain_from :: proc(skeleton: Skeleton, chains: []Sway_Chain, bone: int, allocator := context.allocator) -> (chain: Sway_Chain, ok: bool) {
	context.allocator = allocator
	n := len(skeleton.bones)
	if bone < 0 || bone >= n || skeleton.bones[bone].parent < 0 || sway_is_helper(skeleton.bones[bone].name) {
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
	next := make([]int, n, context.temp_allocator)
	for b, i in skeleton.bones {
		next[i] = -1
		if p := b.parent; p >= bone && !sway_is_helper(b.name) {
			next[p] = next[p] == -1 && !taken[i] ? i : -2
		}
	}
	bones := make([dynamic]int)
	for at := bone; at >= 0; at = next[at] {
		append(&bones, at)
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

// The note of a chain's folder in the model: its title, and its colour when
// the user gave it one ("Left ear [#E0943A]").
sway_folder_name :: proc(c: Sway_Chain, allocator := context.allocator) -> string {
	if c.tinted {
		return fmt.aprintf("%s [#%02X%02X%02X]", sway_title(c), c.tint.r, c.tint.g, c.tint.b, allocator = allocator)
	}
	return strings.clone(sway_title(c), allocator)
}

// A folder's note taken apart again.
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

// The model's own folders, not detection, determine the enabled chains.
// This preserves a hand-made chain even when it crosses a detection
// boundary (e.g. a whole wing joined to its tip). Only the gaps are off.
sway_apply_existing :: proc(chains: ^[dynamic]Sway_Chain, sway: vmdl.Sway, skeleton: Skeleton, height, node_scale: f32, allocator := context.allocator) {
	context.allocator = allocator
	n := len(skeleton.bones)
	scale := node_scale > 0 ? node_scale : 1
	names := sway_bone_index(skeleton)
	world := make([]Transform, n, context.temp_allocator)
	model.rest_world(skeleton, world)
	position := make([][3]f32, n, context.temp_allocator)
	for w, i in world {
		position[i] = w.translation
	}
	rig := analyze(skeleton, context.temp_allocator)
	covered := make([]bool, n, context.temp_allocator)
	radius := make([]f32, n, context.temp_allocator)
	tip := make([][3]f32, n, context.temp_allocator)
	// The bones some joint holds, whichever folder it is in.
	jointed := make(map[string]bool, context.temp_allocator)
	for g in sway.groups {
		for j in g.joints {
			jointed[strings.to_lower(j.child, context.temp_allocator)] = true
		}
	}
	out := make([dynamic]Sway_Chain, 0, len(sway.groups))
	for g in sway.groups {
		for s in g.shapes {
			if i, ok := names[strings.to_lower(s.bone, context.temp_allocator)]; ok {
				radius[i] = s.radius * scale
				tip[i] = model.rotate(world[i].rotation, s.point1 * scale)
			}
		}
		bones := make([dynamic]int, 0, len(g.shapes))
		c := Sway_Chain{edited = true, reason = "the model's loose-bone folder"}
		// Bodies no joint holds are a chain set to Null. A bone's own joints
		// stand together: the one that limits it, then its weld.
		first := g.joints
		take :: proc(c: ^Sway_Chain, bones: ^[dynamic]int, covered: []bool, skeleton: Skeleton, i: int) {
			if len(bones) == 0 {
				c.name = skeleton.bones[i].name
				c.attach = skeleton.bones[i].parent
			}
			covered[i] = true
			append(bones, i)
		}
		held := false
		for s in g.shapes {
			held ||= strings.to_lower(s.bone, context.temp_allocator) in jointed
		}
		if len(g.joints) == 0 && !held {
			c.hold = SWAY_HOLDS[.Null]
			for s in g.shapes {
				if i, ok := names[strings.to_lower(s.bone, context.temp_allocator)]; ok && !covered[i] && skeleton.bones[i].parent >= 0 {
					take(&c, &bones, covered, skeleton, i)
				}
			}
		}
		for j, at in g.joints {
			i, ok := names[strings.to_lower(j.child, context.temp_allocator)]
			if !ok || j.class == .Weld && !j.soft || covered[i] || skeleton.bones[i].parent < 0 {
				continue
			}
			if len(bones) == 0 {
				end := at + 1
				for end < len(g.joints) && g.joints[end].child == j.child {
					end += 1
				}
				first = g.joints[at:end]
			}
			take(&c, &bones, covered, skeleton, i)
		}
		if len(bones) == 0 {
			continue
		}
		c.bones = bones[:]
		end := bones[len(bones) - 1]
		c.tip = linalg.length(tip[end])
		if c.tip > 0 {
			c.tip_way = tip[end] / c.tip
		}
		sway_measure(&c, position)
		c.radii = make([]f32, len(bones))
		for b, k in bones {
			c.radii[k] = radius[b] > 0 ? radius[b] : sway_default_radius(c.length / f32(len(bones)))
		}
		springs := false
		if len(g.joints) > 0 {
			// Its frame is the body's it hangs from.
			body := c.attach
			if i, ok := names[strings.to_lower(first[0].parent, context.temp_allocator)]; ok {
				body = i
			}
			along := sway_along(c, position)
			c.hold, c.settings, springs = sway_read_hold(rig, first, world[body], along, along)
		}
		// Legacy folders have no preset word. Recognise unmodified
		// settings, otherwise use the bone's own suggestion as the base.
		for word, preset in SWAY_PRESET_WORDS {
			if word == g.preset || g.preset == "" && sway_same(c.settings, sway_preset_settings(preset, c.length, height)) {
				c.preset = preset
				break
			}
		}
		if c.preset == .Off {
			c.preset = sway_hint(c.name, .None, false).preset
			if c.preset == .Off {
				c.preset = .Hair
			}
		}
		// A loose chain's model says nothing of the stiffness it had, one
		// with no joint nothing of the damping either.
		if base := sway_preset_settings(c.preset, c.length, height); !springs {
			c.settings.on, c.settings.stiffness = true, base.stiffness
			if c.settings.damping <= 0 {
				c.settings.damping = base.damping
			}
		}
		c.custom = !sway_same(c.settings, sway_preset_settings(c.preset, c.length, height))
		title, tint, tinted := sway_folder_parse(g.name)
		c.label = strings.equal_fold(title, c.name) ? "" : strings.clone(title)
		c.tint, c.tinted = tint, tinted
		append(&out, c)
	}
	// Keep each contiguous run omitted from the saved folders available
	// for editing. An off bone between two enabled runs remains their anchor.
	for c in chains {
		for i := 0; i < len(c.bones); {
			if covered[c.bones[i]] {
				i += 1
				continue
			}
			first := i
			for i < len(c.bones) && !covered[c.bones[i]] {
				i += 1
			}
			off := c
			off.bones, off.radii = c.bones[first:i], c.radii[first:i]
			off.name = skeleton.bones[off.bones[0]].name
			off.attach = skeleton.bones[off.bones[0]].parent
			if i < len(c.bones) {
				gap := position[c.bones[i]] - position[c.bones[i - 1]]
				off.tip = linalg.length(gap)
				if off.tip > 0 {
					off.tip_way = gap / off.tip
				}
			}
			sway_measure(&off, position)
			off.settings, off.custom, off.edited = {}, false, true
			append(&out, off)
		}
	}
	chains^ = out
}

// The chains as ModelDoc's nodes, in the mesh file's units (model units
// divided by node_scale): a capsule on each bone of a swayed chain and what
// holds it to the body before it, a soft weld softer towards the chain's end
// with the chain's joint beside it, in a folder under the chain's name. A chain's first bone is held to the bone it hangs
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
	rig := analyze(skeleton, context.temp_allocator)
	has_body := make([]bool, n, context.temp_allocator)
	if len(bodies) > 0 {
		names := sway_bone_index(skeleton)
		for name in bodies {
			if i, ok := names[strings.to_lower(name, context.temp_allocator)]; ok {
				has_body[i] = true
			}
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
		joints := make([dynamic]vmdl.Physics_Joint, 0, len(c.bones) * (c.hold.joint == .Weld ? 1 : 2))
		along := sway_along(c, rig.position)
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
			base := vmdl.Physics_Joint {
				parent = vmdl.bone_name(skeleton.bones[above].name),
				child  = name,
				origin = bone_local(world[above], frame.translation) * k,
			}
			way := far - frame.translation
			sway_bone_joints(&joints, rig, c, base, world[above], along, linalg.length(way) > 1e-6 ? linalg.normalize(way) : along, sway_taper(i, count))
			above = b
		}
		append(&groups, vmdl.Sway_Group{sway_folder_name(c), SWAY_PRESET_WORDS[c.preset], shapes[:], joints[:]})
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
