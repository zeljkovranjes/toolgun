// Cuts at chosen places: drawn by hand, or put at a character's joints. Each
// parts the model along a plane before the styles break what is left of it. A
// cut has a size, so one through an arm leaves the body beside it whole: only
// the sections of the model whose middle lies in it are cut, and the plane's
// other sections are healed as if it had never been there.
package domain

import "core:math"
import "core:math/linalg"
import "core:slice"

// Inches, in the model's space as s&box has it.
Fracture_Slice :: struct {
	// What the part in front of it is called ("head"), "" for a cut by hand.
	name:   string,
	at:     [3]f32,
	// The way the cut faces, towards the part it takes off.
	normal: [3]f32,
	// The line it was drawn along, and how far it reaches from at that way and
	// across it; 0 for all the way.
	along:  [3]f32,
	reach:  [2]f32,
	// The bone whose limb it takes off, "" for a cut by hand.
	bone:   string,
	// A point on the only part it cuts; none for every part it reaches.
	on:     Maybe([3]f32),
}

// Which bone each point of the meshes moves with.
Fracture_Skin :: struct {
	names:     []string,
	parents:   []int,
	// Per mesh, each vertex's strongest bone, -1 for none; nil for a mesh
	// without skin.
	strongest: [][]i32,
}

// How one part breaks when it is not to break as the rest does.
Fracture_Choice :: struct {
	// A point on the part's surface: the part is the one nearest it.
	at:      [3]f32,
	// Auto for the model's own style.
	style:   Fracture_Style,
	// 0 for its share of the model's pieces.
	count:   int,
	// As the model's settings have them; "" for the model's own.
	inside:  string,
	surface: string,
}

// What a slice did.
Fracture_Sliced :: struct {
	// It went all the way through something.
	cut:    bool,
	// The middle of what it cut and how far that reaches.
	centre: [3]f32,
	radius: f32,
}

// A part the slices leave, before it is broken.
Fracture_Section :: struct {
	name:   string,
	// The bone of the slice that took it off, "" for none.
	bone:   string,
	// The section it was taken off, -1 for one nothing was before.
	from:   int,
	lo, hi: [3]f32,
	// Its choice among the options', -1 for none.
	choice: int,
}

// The face a slice made: what its texture is laid out about.
@(private)
Frac_Cap :: struct {
	centre: [3]f64,
	n:      [3]f64,
	radius: f64,
}

// Parts held together until the styles break them.
@(private)
Frac_Section :: struct {
	name:   string,
	bone:   string,
	from:   int,
	solids: [dynamic]int,
	choice: int,
	// What it breaks as when the model's parts break one by one: what it was
	// taken off does.
	style:  Fracture_Style,
}

// A cut face: the connected triangles a plane left on one side.
@(private = "file")
Face :: struct {
	centre: [3]f64,
	area:   f64,
	// The connected bit of the solid it closes.
	bit:    int,
	radius: f64,
}

@(private = "file")
Half :: struct {
	chain: Frac_Chain,
	bit:   []i32,
	bits:  int,
	// Each triangle's face, -1 for none.
	face:  []i32,
	faces: []Face,
}

@(private = "file")
half_of :: proc(solid: Frac_Solid, s: ^Frac_Scratch, n: [3]f64, d, snap, weld: f64, on_kept: bool, index: i32) -> (h: Half) {
	append(&h.chain.points, ..solid.chain.points[:])
	append(&h.chain.tris, ..solid.chain.tris[:])
	frac_clip(&h.chain, s, n, d, snap, on_kept, 0, index)
	if len(h.chain.tris) == 0 {
		return
	}
	frac_weld(&h.chain, weld)
	tris := h.chain.tris[:]
	h.bit, h.bits = frac_groups(tris, len(h.chain.points))
	parent := make([]i32, len(tris))
	for &p, i in parent {
		p = i32(i)
	}
	edges := frac_edges(tris, context.allocator)
	for i := 0; i < len(edges); {
		k := i
		for ; k < len(edges) && edges[k].key == edges[i].key; k += 1 {}
		for a in i ..< k {
			for b in a + 1 ..< k {
				if tris[edges[a].tri].kind == .Cut && tris[edges[b].tri].kind == .Cut {
					frac_join(parent, edges[a].tri, edges[b].tri)
				}
			}
		}
		i = k
	}
	h.face = make([]i32, len(tris))
	number := make([]i32, len(tris))
	faces := make([dynamic]Face)
	for t, i in tris {
		h.face[i] = -1
		if t.kind != .Cut {
			continue
		}
		root := frac_find(parent, i32(i))
		if number[root] == 0 {
			append(&faces, Face{bit = int(h.bit[i])})
			number[root] = i32(len(faces))
		}
		h.face[i] = number[root] - 1
		f := &faces[h.face[i]]
		a := frac_area(h.chain.points[:], t)
		f.area += a
		f.centre += (h.chain.points[t.p[0]] + h.chain.points[t.p[1]] + h.chain.points[t.p[2]]) / 3 * a
	}
	for &f in faces {
		f.centre /= max(f.area, 1e-300)
	}
	for t, i in tris {
		if h.face[i] >= 0 {
			f := &faces[h.face[i]]
			for v in t.p {
				f.radius = max(f.radius, hull_length(h.chain.points[v] - f.centre))
			}
		}
	}
	h.faces = faces[:]
	return
}

// The solid parted by a slice: behind keeps its place, front is what the
// slice takes off. cut is false, and the solid as it was, when nothing comes
// off.
@(private)
frac_slice_solid :: proc(source: ^Frac_Source, solid: Frac_Solid, s: ^Frac_Scratch, slice_: Fracture_Slice, index: i32, caps: ^[dynamic]Frac_Cap, sliced: ^Fracture_Sliced) -> (behind, front: Frac_Solid, cut: bool) {
	n := hull_normalize(frac_wide(slice_.normal))
	at := frac_wide(slice_.at)
	d := hull_dot(n, at)
	// Off the solid altogether?
	lo, hi := solid.lo, solid.hi
	near := [3]f64{n.x > 0 ? lo.x : hi.x, n.y > 0 ? lo.y : hi.y, n.z > 0 ? lo.z : hi.z}
	far := lo + hi - near
	// What only touches the plane, as the two sides of an earlier cut there
	// do, is not cut into slivers.
	slack := 10 * source.weld
	if hull_dot(n, near) >= d - slack || hull_dot(n, far) <= d + slack {
		return solid, {}, false
	}
	snap := source.weld * 0.1
	a := half_of(solid, s, n, d, snap, source.weld, true, index)
	b := half_of(solid, s, -n, -d, snap, source.weld, false, index)
	if len(a.faces) == 0 || len(b.faces) == 0 {
		return solid, {}, false
	}

	u := frac_wide(slice_.along)
	u -= n * hull_dot(n, u)
	v: [3]f64
	if hull_length(u) < 1e-6 {
		u, v = frac_basis(n)
	} else {
		u = hull_normalize(u)
		v = hull_cross(n, u)
	}
	within :: proc(p, at, u, v: [3]f64, reach: [2]f32) -> bool {
		q := p - at
		return (reach.x <= 0 || abs(hull_dot(q, u)) <= f64(reach.x)) && (reach.y <= 0 || abs(hull_dot(q, v)) <= f64(reach.y))
	}

	// Each face against the one it lies on across the plane; a face the slice
	// does not reach is healed, and what it parts is one again.
	parent := make([]i32, a.bits + b.bits)
	for &p, i in parent {
		p = i32(i)
	}
	across := make([]int, len(a.faces))
	healed_a, healed_b := make([]bool, len(a.faces)), make([]bool, len(b.faces))
	taken := make([]bool, len(b.faces))
	for f, i in a.faces {
		across[i] = -1
		best := math.F64_MAX
		for g, k in b.faces {
			apart := hull_length(f.centre - g.centre) + abs(math.sqrt(f.area) - math.sqrt(g.area))
			if !taken[k] && apart < best {
				best, across[i] = apart, k
			}
		}
		if across[i] < 0 {
			healed_a[i] = true
			continue
		}
		taken[across[i]] = true
		if !within(f.centre, at, u, v, slice_.reach) {
			healed_a[i], healed_b[across[i]] = true, true
			frac_join(parent, i32(f.bit), i32(a.bits + b.faces[across[i]].bit))
		}
	}
	for t, k in taken {
		healed_b[k] ||= !t
	}
	// A face whose two sides hang together another way round takes nothing
	// off: a slit is no cut.
	owns_front := make([]bool, len(parent))
	owns_behind := make([]bool, len(parent))
	for f, i in a.faces {
		if healed_a[i] {
			continue
		}
		x, y := frac_find(parent, i32(f.bit)), frac_find(parent, i32(a.bits + b.faces[across[i]].bit))
		if x == y {
			healed_a[i], healed_b[across[i]] = true, true
			continue
		}
		owns_behind[x], owns_front[y] = true, true
	}
	any_front := false
	for owns, i in owns_front {
		any_front ||= owns && !owns_behind[i]
	}
	if !any_front {
		return solid, {}, false
	}

	Side :: struct {
		chain: Frac_Chain,
	}
	sides: [2]Side
	cap_of := make([]i32, len(a.faces))
	for f, i in a.faces {
		cap_of[i] = -1
		if healed_a[i] {
			continue
		}
		x, y := frac_find(parent, i32(f.bit)), frac_find(parent, i32(a.bits + b.faces[across[i]].bit))
		if !(owns_front[y] && !owns_behind[y]) || owns_front[x] && !owns_behind[x] {
			// Both sides of it stay together.
			healed_a[i], healed_b[across[i]] = true, true
			continue
		}
		cap_of[i] = i32(len(caps))
		append(caps, Frac_Cap{f.centre, n, f.radius})
		if !sliced.cut || f32(f.radius) > sliced.radius {
			sliced.centre, sliced.radius = frac_narrow(f.centre), f32(f.radius)
		}
		sliced.cut = true
	}
	for half, which in ([2]Half{a, b}) {
		base: [2]u32
		for &side, k in sides {
			base[k] = u32(len(side.chain.points))
			append(&side.chain.points, ..half.chain.points[:])
		}
		for t, i in half.chain.tris {
			root := frac_find(parent, half.bit[i] + i32(which == 0 ? 0 : a.bits))
			to := owns_front[root] && !owns_behind[root] ? 1 : 0
			o := t
			if f := half.face[i]; f >= 0 {
				if which == 0 && healed_a[f] || which == 1 && healed_b[f] {
					continue
				}
				own := int(f)
				if which == 1 {
					for k, j in across {
						if k == int(f) {
							own = j
						}
					}
				}
				o.kind, o.key = .Slice, cap_of[own]
			}
			o.p += base[to]
			append(&sides[to].chain.tris, o)
		}
	}
	made: [2]Frac_Solid
	for &side, k in sides {
		if len(side.chain.tris) == 0 {
			return solid, {}, false
		}
		made[k] = frac_solid_of(side.chain.points[:], side.chain.tris[:])
		frac_weld(&made[k].chain, 3 * source.weld)
		_, _ = frac_close(&made[k].chain, &s.fill, index)
		frac_measure(&made[k])
		made[k].name, made[k].material, made[k].hollow = solid.name, solid.material, solid.hollow
		if made[k].volume < 1e-9 * source.diagonal * source.diagonal * source.diagonal {
			// Nothing to speak of comes off.
			return solid, {}, false
		}
	}
	return made[0], made[1], true
}

// How near a solid comes to another, over a few points of each; reach when
// that is no nearer.
@(private = "file")
solid_apart :: proc(a, b: Frac_Solid, reach: f64) -> f64 {
	gap: [3]f64
	for c in 0 ..< 3 {
		gap[c] = max(a.lo[c] - b.hi[c], b.lo[c] - a.hi[c], 0)
	}
	if hull_length(gap) >= reach {
		return reach
	}
	FEW :: 64
	best := reach * reach
	few_a, few_b := min(len(a.chain.points), FEW), min(len(b.chain.points), FEW)
	for i in 0 ..< few_a {
		p := a.chain.points[i * len(a.chain.points) / few_a]
		for k in 0 ..< few_b {
			e := b.chain.points[k * len(b.chain.points) / few_b] - p
			best = min(best, hull_dot(e, e))
		}
	}
	return math.sqrt(best)
}

// The share of a solid's surface that moves with a limb; -1 when it has no
// skin to tell by.
@(private = "file")
limb_share :: proc(source: ^Frac_Source, skin: Fracture_Skin, limb: []bool, solid: Frac_Solid) -> (mine, share: f64) {
	total: f64
	for t in solid.chain.tris {
		if t.src < 0 || t.kind != .Outside {
			continue
		}
		mesh := source.mesh[t.src]
		if int(mesh) >= len(skin.strongest) || skin.strongest[mesh] == nil {
			continue
		}
		area := frac_area(solid.chain.points[:], t) / 3
		first := int(source.first[t.src])
		for k in 0 ..< 3 {
			if bone := skin.strongest[mesh][source.meshes[mesh].indices[first + k]]; bone >= 0 {
				total += area
				mine += limb[bone] ? area : 0
			}
		}
	}
	return mine, total > 0 ? mine / total : -1
}

// Whether a solid is the stump of the limb: before the cut and in line with
// it. It holds what is left of what the cut goes through.
@(private = "file")
limb_before :: proc(solid: Frac_Solid, cut: Fracture_Slice, n: [3]f64, d: f64) -> bool {
	far: f64 = -math.F64_MAX
	for p in solid.chain.points {
		far = max(far, hull_dot(n, p))
	}
	reach := f64(max(cut.reach.x, cut.reach.y))
	if reach <= 0 || far > d + 0.25 * reach {
		return false
	}
	aside := (solid.lo + solid.hi) / 2 - frac_wide(cut.at)
	aside -= n * hull_dot(n, aside)
	return hull_length(aside) < 0.75 * reach
}

// Under this share of a limb's skin a solid is none of it, and a limb's cut
// passes it by.
@(private = "file")
LIMB_LEAST :: 0.05
// Over this share it is the limb's alone, and what a cut leaves of it on the
// body is kept there only when it is more than a stub.
@(private = "file")
LIMB_ALL :: 0.95
@(private = "file")
LIMB_STUB :: 0.2
@(private = "file")
LIMB_AROUND :: 1.4

// Parts every section a slice reaches; the solids no slice cuts go with the
// limb they move with, or else with the side they lie by. Everything is made
// in context.allocator.
@(private)
frac_slice :: proc(source: ^Frac_Source, solids: ^[dynamic]Frac_Solid, sections: ^[dynamic]Frac_Section, slices: []Fracture_Slice, skin: Fracture_Skin, done: []Fracture_Sliced) {
	s: Frac_Scratch
	for cut, index in slices {
		// The bones of the limb it takes off.
		limb: []bool
		if cut.bone != "" {
			limb = make([]bool, len(skin.names))
			found := false
			for i in 0 ..< len(skin.names) {
				for at := i; at >= 0 && !limb[i]; at = skin.parents[at] {
					limb[i] = skin.names[at] == cut.bone
				}
				found ||= limb[i]
			}
			if !found {
				limb = nil
			}
		}
		if cut.normal == {} {
			continue
		}
		n := hull_normalize(frac_wide(cut.normal))
		d := hull_dot(n, frac_wide(cut.at))
		// How much skin the limb has in all, and each solid's share of it.
		mine: f64
		if limb != nil {
			for solid in solids {
				area, _ := limb_share(source, skin, limb, solid)
				mine += area
			}
		}
		only := -1
		if p, has := cut.on.?; has {
			only = frac_section_at(solids[:], sections[:], frac_wide(p))
		}
		// What it takes off is not cut by it again.
		before := len(sections)
		// A named part is one, whatever it is taken off: a leg with the plate
		// that lies over it.
		named := -1
		for k in 0 ..< before {
			if only >= 0 && k != only {
				continue
			}
			section := &sections[k]
			front, behind := make([dynamic]int), make([dynamic]int)
			loose := make([dynamic]int)
			// What moves with the limb and is not cut comes off with it, and
			// what moves with something else stays.
			whole := make([dynamic]int)
			for i in section.solids {
				share, held := f64(-1), f64(0)
				if limb != nil {
					held, share = limb_share(source, skin, limb, solids[i])
				}
				if share >= 0 && share < LIMB_LEAST && held < LIMB_LEAST * mine {
					append(&behind, i)
					continue
				}
				here: Fracture_Sliced
				back, off, parted := frac_slice_solid(source, solids[i], &s, cut, i32(i), &source.caps, &here)
				reach := max(cut.reach.x, cut.reach.y)
				if parted && share > LIMB_ALL && (back.volume < LIMB_STUB * solids[i].volume || reach > 0 && here.radius > LIMB_AROUND * reach) {
					// A shell of the limb alone, cut at its very root: the sliver
					// left would hang in the air. One wider than the cut is not
					// what it goes through but lies around it: hair at a neck.
					append(&whole, i)
					continue
				}
				if here.cut && (!done[index].cut || here.radius > done[index].radius) {
					done[index] = here
				}
				if !parted && share >= 0 {
					append(share > 0.5 && !limb_before(solids[i], cut, n, d) ? &whole : &behind, i)
					continue
				}
				if !parted {
					append(&loose, i)
					continue
				}
				solids[i] = back
				append(&behind, i)
				append(&front, len(solids))
				append(solids, off)
			}
			append(&front, ..whole[:])
			if len(front) > 0 && len(behind) == 0 && len(loose) == 0 {
				// All of it is the limb: there is nothing to take it off.
				continue
			}
			if len(whole) > 0 {
				done[index].cut = true
			}
			if len(front) == 0 {
				// Nothing is cut through, but parts that only touch may lie on
				// either side of a slice without an end.
				if cut.reach != {} || len(loose) < 2 {
					continue
				}
				for i in loose {
					append(hull_dot(n, (solids[i].lo + solids[i].hi) / 2) > d ? &front : &behind, i)
				}
				if len(front) == 0 || len(behind) == 0 {
					continue
				}
				done[index].cut = true
				clear(&loose)
			}
			// The rest go on from there, the nearest first: a hand follows the
			// forearm it touches, whichever side that has gone to.
			ahead := make([dynamic]int)
			for i in loose {
				if hull_dot(n, (solids[i].lo + solids[i].hi) / 2) > d {
					append(&ahead, i)
				} else {
					append(&behind, i)
				}
			}
			near := make([]f64, len(ahead))
			with_front := make([]bool, len(ahead))
			for &x in near {
				x = 4 * source.diagonal
			}
			meet :: proc(solids: []Frac_Solid, ahead: []int, near: []f64, with_front: []bool, solid: int, is_front: bool) {
				for i, a in ahead {
					if i >= 0 {
						if apart := solid_apart(solids[i], solids[solid], near[a]); apart < near[a] {
							near[a], with_front[a] = apart, is_front
						}
					}
				}
			}
			for j in front {
				meet(solids[:], ahead[:], near, with_front, j, true)
			}
			for j in behind {
				meet(solids[:], ahead[:], near, with_front, j, false)
			}
			for _ in 0 ..< len(ahead) {
				pick := -1
				for i, a in ahead {
					if i >= 0 && (pick < 0 || near[a] < near[pick]) {
						pick = a
					}
				}
				i := ahead[pick]
				ahead[pick] = -1
				append(with_front[pick] ? &front : &behind, i)
				meet(solids[:], ahead[:], near, with_front, i, with_front[pick])
			}
			name := cut.name != "" ? cut.name : section.name
			sections[k].solids = behind
			if named >= 0 {
				append(&sections[named].solids, ..front[:])
				continue
			}
			if cut.name != "" {
				named = len(sections)
			}
			append(sections, Frac_Section{name = name, bone = cut.bone, from = k, solids = front, choice = -1, style = sections[k].style})
		}
	}
	for &solid, i in solids {
		for &t in solid.chain.tris {
			t.solid = i32(i)
		}
	}
}

// The section whose surface lies nearest a point.
@(private)
frac_section_at :: proc(solids: []Frac_Solid, sections: []Frac_Section, p: [3]f64) -> (at: int) {
	at = -1
	best := math.F64_MAX
	for section, k in sections {
		for i in section.solids {
			gap := [3]f64{}
			for c in 0 ..< 3 {
				gap[c] = max(solids[i].lo[c] - p[c], p[c] - solids[i].hi[c], 0)
			}
			if hull_dot(gap, gap) >= best {
				continue
			}
			for t in solids[i].chain.tris {
				// The model's own surface: a cut's two faces lie on each other.
				if t.kind != .Outside {
					continue
				}
				points := solids[i].chain.points[:]
				q := frac_nearest(p, points[t.p[0]], points[t.p[1]], points[t.p[2]]) - p
				if e := hull_dot(q, q); e < best {
					best, at = e, k
				}
			}
		}
	}
	return
}

// The point of a triangle nearest p (Ericson, Real-Time Collision Detection).
@(private = "file")
frac_nearest :: proc(p, a, b, c: [3]f64) -> [3]f64 {
	ab, ac, ap := b - a, c - a, p - a
	d1, d2 := hull_dot(ab, ap), hull_dot(ac, ap)
	if d1 <= 0 && d2 <= 0 {
		return a
	}
	bp := p - b
	d3, d4 := hull_dot(ab, bp), hull_dot(ac, bp)
	if d3 >= 0 && d4 <= d3 {
		return b
	}
	vc := d1 * d4 - d3 * d2
	if vc <= 0 && d1 >= 0 && d3 <= 0 {
		return a + ab * (d1 / max(d1 - d3, 1e-300))
	}
	cp := p - c
	d5, d6 := hull_dot(ab, cp), hull_dot(ac, cp)
	if d6 >= 0 && d5 <= d6 {
		return c
	}
	vb := d5 * d2 - d1 * d6
	if vb <= 0 && d2 >= 0 && d6 <= 0 {
		return a + ac * (d2 / max(d2 - d6, 1e-300))
	}
	va := d3 * d6 - d5 * d4
	if va <= 0 && d4 - d3 >= 0 && d5 - d6 >= 0 {
		return b + (c - b) * ((d4 - d3) / max((d4 - d3) + (d5 - d6), 1e-300))
	}
	total := va + vb + vc
	if total == 0 {
		return a
	}
	return a + ab * (vb / total) + ac * (vc / total)
}

// ---- where a limb is cut --------------------------------------------------------------------

// How far down a limb, as a share of it, a joint's cut may move to get clear
// of the body, and how much wider than the limb the cut may be.
@(private = "file")
LIMB_FURTHEST :: 0.45
@(private = "file")
LIMB_WIDEST :: 1.35
// How far the cut's middle may lie off the limb, as a share of the limb's
// width.
@(private = "file")
LIMB_ASIDE :: 0.35

// The shell each point is of: points in one place are one, as the mesh has
// them doubled at its texture's seams.
fracture_shells :: proc(points: [][3]f32, indices: []u32, allocator := context.allocator) -> (shell: []int, count: int) {
	parent := make([]i32, len(points), context.temp_allocator)
	first := make(map[[3]f32]i32, len(points), context.temp_allocator)
	for p, i in points {
		at := first[p] or_else i32(i)
		first[p], parent[i] = at, at
	}
	for t := 0; t + 2 < len(indices); t += 3 {
		frac_join(parent, i32(indices[t]), i32(indices[t + 1]))
		frac_join(parent, i32(indices[t]), i32(indices[t + 2]))
	}
	shell = make([]int, len(points), allocator)
	number := make([]int, len(points), context.temp_allocator)
	for i in 0 ..< len(points) {
		root := frac_find(parent, i32(i))
		if number[root] == 0 {
			count += 1
			number[root] = count
		}
		shell[i] = number[root] - 1
	}
	return
}

// The cut that takes a limb off: across it, as near its joint as the section
// there is the limb's alone. points are inches; from is the joint and to the
// limb's far end; girth is how far its skin reaches from the line between.
// ok is false when no section lies around the limb: it is in the body there.
// loose takes the narrowest place there is, for a limb as thick as what it
// hangs from: a head without a neck.
fracture_limb_slice :: proc(points: [][3]f32, indices: []u32, name: string, from, to: [3]f32, girth: f32, loose := false) -> (cut: Fracture_Slice, ok: bool) {
	way := to - from
	length := f32(hull_length(frac_wide(way)))
	if length <= 0 {
		return
	}
	normal := way / length
	half := from + way * 0.5
	centre_there, middle := limb_section(points, indices, half, normal) or_return
	if girth > 0 {
		middle = min(middle, girth)
	}
	STEPS :: 9
	for k in 0 ..= STEPS {
		at := from + way * (LIMB_FURTHEST * f32(k) / STEPS)
		centre, radius, found := limb_section(points, indices, at, normal)
		if !found {
			continue
		}
		// One that lies beside the limb, not around it, is more than the limb:
		// both legs where they meet.
		aside := f32(hull_length(frac_wide((centre - at) - (centre_there - half))))
		if loose ? ok && radius >= cut.reach.x : radius > LIMB_WIDEST * middle || aside > LIMB_ASIDE * middle {
			continue
		}
		u, _ := frac_basis(frac_wide(normal))
		cut, ok = {name = name, at = centre, normal = normal, along = frac_narrow(u), reach = {radius, radius}}, true
		if !loose {
			return
		}
	}
	return
}

// The outline a plane draws around a point of the model, the nearest one when
// none is around it: its middle and how far it reaches.
@(private = "file")
limb_section :: proc(points: [][3]f32, indices: []u32, at, normal: [3]f32) -> (centre: [3]f32, radius: f32, ok: bool) {
	n, o := frac_wide(normal), frac_wide(at)
	d := hull_dot(n, o)
	ends := make([dynamic][3]f64, context.temp_allocator)
	seen := make(map[u64]u32, 256, context.temp_allocator)
	parent := make([dynamic]i32, context.temp_allocator)
	for t := 0; t + 2 < len(indices); t += 3 {
		hit: [2]u32
		count := 0
		for k in 0 ..< 3 {
			i, j := indices[t + k], indices[t + (k + 1) % 3]
			p, q := frac_wide(points[i]), frac_wide(points[j])
			a, b := hull_dot(n, p) - d, hull_dot(n, q) - d
			if (a < 0) == (b < 0) || count == 2 {
				continue
			}
			key := frac_edge_key(i, j)
			id, found := seen[key]
			if !found {
				id = u32(len(ends))
				seen[key] = id
				append(&ends, p + (q - p) * (a / (a - b)))
				append(&parent, i32(id))
			}
			hit[count] = id
			count += 1
		}
		if count == 2 {
			frac_join(parent[:], i32(hit[0]), i32(hit[1]))
		}
	}
	if len(ends) == 0 {
		return
	}
	// Corners the mesh has doubled at its texture's seams are one.
	Corner :: struct {
		cell: [3]i64,
		id:   i32,
	}
	corners := make([]Corner, len(ends), context.temp_allocator)
	for p, i in ends {
		corners[i] = {{i64(math.round(p.x * 1e3)), i64(math.round(p.y * 1e3)), i64(math.round(p.z * 1e3))}, i32(i)}
	}
	slice.sort_by(corners, proc(a, b: Corner) -> bool {
		return a.cell.x != b.cell.x ? a.cell.x < b.cell.x : a.cell.y != b.cell.y ? a.cell.y < b.cell.y : a.cell.z < b.cell.z
	})
	for c, i in corners[1:] {
		if c.cell == corners[i].cell {
			frac_join(parent[:], c.id, corners[i].id)
		}
	}
	Loop :: struct {
		lo, hi: [3]f64,
		used:   bool,
	}
	loops := make([]Loop, len(ends), context.temp_allocator)
	for p, i in ends {
		l := &loops[frac_find(parent[:], i32(i))]
		if !l.used {
			l^ = {p, p, true}
		}
		for c in 0 ..< 3 {
			l.lo[c], l.hi[c] = min(l.lo[c], p[c]), max(l.hi[c], p[c])
		}
	}
	best := math.F64_MAX
	for l in loops {
		if !l.used {
			continue
		}
		middle, half := (l.lo + l.hi) / 2, hull_length(l.hi - l.lo) / 2
		// Around the point, the largest: a sleeve about an arm.
		away := hull_length(middle - o)
		score := away <= half ? -half : away
		if half > 0 && score < best {
			best, ok = score, true
			centre, radius = frac_narrow(middle), f32(half)
		}
	}
	return
}

// The cut a line drawn over the model makes: straight away from the viewer,
// as long as the line and as deep as what it cuts. a and b are its ends, view
// the way towards the viewer, lo and hi the bounds of what it is drawn over. It
// faces away from the middle of the model, so what it takes off is the outer
// side.
fracture_line_slice :: proc(a, b, view, middle: [3]f32, lo, hi: [3]f32) -> (cut: Fracture_Slice, ok: bool) {
	line := b - a
	long := linalg.length(line)
	away := linalg.normalize0(view)
	normal := linalg.normalize0(linalg.cross(line, away))
	if long <= 1e-4 || normal == {} {
		return
	}
	cut.at = (a + b) / 2
	cut.at += away * linalg.dot((lo + hi) / 2 - cut.at, away)
	if linalg.dot(cut.at - middle, normal) < 0 {
		normal = -normal
	}
	cut.normal, cut.along = normal, line / long
	cut.reach.x = long / 2
	return cut, true
}

// Three decimals are finer than any cut has to be, and keep a list of them
// readable.
fracture_slice_round :: proc(cut: Fracture_Slice) -> Fracture_Slice {
	round :: proc(v: [$N]f32, by: f32) -> (out: [N]f32) {
		for x, i in v {
			out[i] = math.round(x * by) / by
		}
		return
	}
	out := cut
	out.at, out.reach = round(cut.at, 1000), round(cut.reach, 1000)
	if p, has := cut.on.?; has {
		out.on = round(p, 1000)
	}
	out.normal, out.along = round(cut.normal, 1e5), round(cut.along, 1e5)
	return out
}
