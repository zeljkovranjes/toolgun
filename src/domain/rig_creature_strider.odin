// A body that walks on two legs and lies level over them, with a neck before it
// and most often a tail behind: a wading bird, an ostrich, a dinosaur. Its joints
// are read off the shape itself, as shares of a height fit no two of them: a
// crane is half legs and neck, a hen is neither.
package domain

import "base:runtime"
import "core:fmt"
import "core:math"

@(private)
Strider :: struct {
	legs:     [2]Strider_Leg,
	// The body's middle line from its rear to its front, and how thick it is.
	back:     [][3]f32,
	round:    f32,
	// From where the neck leaves the body up to the head.
	neck:     [][3]f32,
	neck_length: f32,
	head:     [3]f32,
	// Away from the body, none for a stump.
	tail:     [][3]f32,
	// Points of the surface that are spoken for.
	used:     []bool,
}

@(private)
Strider_Leg :: struct {
	hip, knee, hock, foot, toe: [3]f32,
	has_toe: bool,
}

// How many heights a leg is looked at.
@(private = "file")
SLABS :: 24

// Whether a shape stands so, for a body that fits no other kind. In doubt it
// does not: a neck or a tail has to be there to be seen.
@(private)
creature_strides :: proc(s: Creature_Shape) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	ext := s.hi - s.lo
	g := vert_grid_build(s, ext, max(ext.x, ext.y, ext.z))
	b, ok := vert_strider(&g)
	return ok && b.neck_length > .12*ext.y && (len(b.tail) > 0 || b.neck_length > .25*ext.y)
}

@(private)
vert_strider :: proc(g: ^Vert_Grid) -> (b: Strider, ok: bool) {
	s, height := g.s, g.ext.y
	if !g.has_interior || height < .35*g.ext.z {
		return
	}
	n := len(s.points)
	b.used = make([]bool, n, context.temp_allocator)

	// The roomiest place on the middle plane is the body, and it goes on to the
	// rear and the front while it stays about as thick.
	mid, _, _ := vert_cell_coords(g, {s.mid, s.lo.y, s.lo.z})
	room :: proc(g: ^Vert_Grid, mid, y, z: int) -> f32 {
		return g.clearance[mid+g.nx*(y+g.ny*z)]
	}
	top_y, top_z := 0, 0
	for z in 1 ..< g.nz-1 {
		for y in 1 ..< g.ny-1 {
			if c := room(g, mid, y, z); c > b.round && vert_cell_center(g, mid, y, z).y > s.lo.y + .3*height {
				b.round, top_y, top_z = c, y, z
			}
		}
	}
	if b.round < 1.5*g.cs {
		return
	}
	Station :: struct {
		at:        [3]f32,
		low, high: f32,
	}
	station :: proc(g: ^Vert_Grid, mid, y, z: int) -> Station {
		lo, hi := y, y
		for lo > 1 && !g.ext_air[mid+g.nx*(lo-1+g.ny*z)] {
			lo -= 1
		}
		for hi < g.ny-2 && !g.ext_air[mid+g.nx*(hi+1+g.ny*z)] {
			hi += 1
		}
		at := vert_cell_center(g, mid, y, z)
		at.x = g.s.mid
		return {at, vert_cell_center(g, mid, lo, z).y, vert_cell_center(g, mid, hi, z).y}
	}
	stations := make([dynamic]Station, context.temp_allocator)
	for way in ([2]int{-1, 1}) {
		y := top_y
		for z := top_z + (way > 0 ? 1 : 0); z > 0 && z < g.nz-1; z += way {
			best := y
			for try in max(1, y-1) ..= min(g.ny-2, y+1) {
				if room(g, mid, try, z) > room(g, mid, best, z) {
					best = try
				}
			}
			if room(g, mid, best, z) < .55*b.round {
				break
			}
			y = best
			if way < 0 {
				inject_at(&stations, 0, station(g, mid, y, z))
			} else {
				append(&stations, station(g, mid, y, z))
			}
		}
	}
	if len(stations) < 3 {
		return
	}
	rear, front := stations[0].at, stations[len(stations)-1].at
	if front.z-rear.z < 1.1*b.round {
		return
	}
	line := make([][3]f32, len(stations), context.temp_allocator)
	for st, i in stations {
		// Between its back and its belly, as its clearance is the same over much
		// of a deep body.
		line[i] = {s.mid, .5*(st.at.y + .5*(st.low+st.high)), st.at.z}
	}
	b.back = line
	middle := line[len(line)/2]

	for &leg, side in b.legs {
		leg = strider_leg(g, side == 0 ? 1 : -1, middle.y - .6*b.round, rear.z - 2*b.round, front.z + 2*b.round, b.used) or_return
	}
	if min(b.legs[0].hip.y, b.legs[1].hip.y)-s.lo.y < .25*height {
		return
	}

	// What is on the middle plane before and behind the body, without the body.
	inside := make([]bool, n, context.temp_allocator)
	for p, i in s.points {
		if p.z < rear.z || p.z > front.z || abs(p.x-s.mid) > 1.15*b.round {
			continue
		}
		at := clamp(int((p.z-rear.z)/g.cs+.5), 0, len(stations)-1)
		inside[i] = p.y > stations[at].low-1.5*g.cs && p.y < stations[at].high+1.5*g.cs
	}
	neck, neck_ends, has_neck := strider_branch(g, b, inside, front, 1)
	if !has_neck || neck.length < .08*height {
		return
	}
	head := strider_head(neck)
	b.head = vert_snap_inside(g, strider_along(neck, head), 2*g.cs, true)
	b.neck_length = head*neck.length
	hips := .5*(b.legs[0].hip+b.legs[1].hip)
	if b.head.z < hips.z && b.head.y < middle.y+2*b.round {
		return
	}
	joints := clamp(int(b.neck_length/(.13*height)+.5), 1, 4)
	b.neck = make([][3]f32, joints, context.temp_allocator)
	for &p, k in b.neck {
		p = strider_along(neck, head*(.12+.88*f32(k)/f32(joints)))
	}
	if tail, ends, has := strider_branch(g, b, inside, rear, -1); has && tail.length > max(.07*height, .7*b.round) {
		count := clamp(int(tail.length/(.11*height)+.5), 1, 5)
		chain := make([dynamic][3]f32, context.temp_allocator)
		last := rear
		for k in 0 ..< count {
			p := strider_along(tail, .12+.88*f32(k)/f32(count))
			if k > 0 && rig_distance(p, last) < .4*tail.length/f32(count) {
				continue
			}
			append(&chain, p)
			last = p
		}
		b.tail = chain[:]
		for i in ends.pts {
			b.used[i] = true
		}
	}
	for i in neck_ends.pts {
		b.used[i] = true
	}
	for flag, i in inside {
		b.used[i] ||= flag && abs(s.points[i].x-s.mid) < 1.05*b.round
	}
	return b, true
}

// A neck or a tail: its middle from where it leaves the body, and how much skin
// there is round each part of it.
@(private = "file")
Branch :: struct {
	centers: [][3]f32,
	counts:  []int,
	length:  f32,
}

@(private = "file")
strider_branch :: proc(g: ^Vert_Grid, b: Strider, inside: []bool, end: [3]f32, way: f32) -> (branch: Branch, cluster: Vert_Cluster, ok: bool) {
	mask := make([]bool, len(g.s.points), context.temp_allocator)
	for p, i in g.s.points {
		mask[i] = !inside[i] && !b.used[i] && abs(p.x-g.s.mid) < (way > 0 ? f32(1.2) : f32(1.6))*b.round && p.y > end.y-(way > 0 ? f32(1) : f32(1.5))*b.round && (way > 0 ? p.z > end.z-b.round : p.z < end.z+.5*b.round)
	}
	longest: f32
	for c in vert_components(g, mask, 2) {
		near := max(f32)
		for i in c.pts {
			near = min(near, rig_distance(g.s.points[i], end))
		}
		if size := rig_length(c.max_p-c.min_p); len(c.pts) >= 12 && near < 1.6*b.round+2*g.cs && size > longest {
			cluster, longest = c, size
		}
	}
	if longest == 0 {
		return
	}
	own := make([]bool, len(mask), context.temp_allocator)
	vert_mark_cluster(own, cluster)
	dist, length := vert_geodesic(g, own, vert_nearest_seeds(g, own, end, 6), 2)
	if length < 3*g.cs {
		return
	}
	bins := clamp(int(length/(1.3*g.cs)), 6, 40)
	centers, _, counts := vert_geodesic_profile(g, own, dist, length, bins, false)
	for &c in centers {
		c.x = g.s.mid
	}
	return {centers, counts, length}, cluster, true
}

@(private = "file")
strider_along :: proc(branch: Branch, t: f32) -> [3]f32 {
	p, _ := vert_sample_profile(branch.centers, branch.counts, t)
	return p
}

// Where on its neck a head is: where the skin round it grows most again after the
// neck was thinnest, and there in the back of the skull, as that is where it turns
// and where it comes off. A beak or a snout after it is no part of the neck.
// Without such a place it is the last fifth.
@(private = "file")
strider_head :: proc(neck: Branch) -> f32 {
	n := len(neck.counts)
	round := make([]f32, n, context.temp_allocator)
	for &r, i in round {
		sum, count := 0, 0
		for k in max(0, i-1) ..= min(n-1, i+1) {
			sum += neck.counts[k]
			count += 1
		}
		r = f32(sum)/f32(count)
	}
	best, low, at := f32(0), f32(0), -1
	// The first rings are only as large as the spot they spread from.
	from := max(n/6, 1)
	thinnest := round[min(from, n-1)]
	for r, i in round {
		if i < from {
			continue
		}
		thinnest = min(thinnest, r)
		if r-thinnest > best && r > 1.2*thinnest {
			best, low, at = r-thinnest, thinnest, i
		}
	}
	if at < 0 {
		return .8
	}
	begins := at
	for begins > from && round[begins-1] > low+.5*best {
		begins -= 1
	}
	return .5*f32(begins+at)/f32(max(n-1, 1))
}

// One leg, by the middle of its column at each height from the foot up to where
// it goes into the body.
@(private = "file")
strider_leg :: proc(g: ^Vert_Grid, sign, top, rear, front: f32, used: []bool) -> (leg: Strider_Leg, ok: bool) {
	s, height := g.s, g.ext.y
	beside :: proc(s: Creature_Shape, p: [3]f32, sign, least: f32) -> bool {
		return (p.x-s.mid)*sign > least
	}
	low := max(f32)
	for p in s.points {
		if beside(s, p, sign, .02*height) && p.z > rear && p.z < front {
			low = min(low, p.y)
		}
	}
	if low > s.lo.y+.15*height || top-low < .2*height {
		return
	}
	// One foot, not a front and a hind one.
	BINS :: 24
	bins: [BINS]int
	sum: [3]f32
	total := 0
	tip := min(f32)
	for p in s.points {
		if beside(s, p, sign, .02*height) && p.y < low+.05*height && p.z > rear && p.z < front {
			bins[clamp(int((p.z-rear)/(front-rear)*BINS), 0, BINS-1)] += 1
			sum += p
			total += 1
			tip = max(tip, p.z)
		}
	}
	first, last, filled := -1, -1, 0
	for c, i in bins {
		if c*50 > total {
			if first < 0 {
				first = i
			}
			last = i
			filled += 1
		}
	}
	if total < 4 || last-first+1-filled > 3 {
		return
	}
	sole := sum/f32(total)

	Slab :: struct {
		at:   [3]f32,
		wide: f32,
	}
	column := make([dynamic]Slab, 0, SLABS, context.temp_allocator)
	on, off := 0, 0
	step := (top-low)/SLABS
	at := sole
	for k in 0 ..< SLABS {
		y := low + (f32(k)+.5)*step
		reach := k < 4 ? .14*height : .08*height
		lo, hi := ([3]f32)(max(f32)), ([3]f32)(min(f32))
		mean: [3]f32
		count := 0
		for p, i in s.points {
			if abs(p.y-y) > .6*max(step, g.cs*.5) || !beside(s, p, sign, 0) {
				continue
			}
			if (p.x-at.x)*(p.x-at.x)+(p.z-at.z)*(p.z-at.z) > reach*reach {
				if k >= 4 && k < SLABS/2 && p.z > rear && p.z < front && beside(s, p, sign, .02*height) {
					off += 1
				}
				continue
			}
			if k >= 4 && k < SLABS/2 {
				on += 1
			}
			mean += p
			count += 1
			lo, hi = rig_vmin(lo, p), rig_vmax(hi, p)
			used[i] = true
		}
		if count == 0 {
			continue
		}
		mean /= f32(count)
		// Seen from all round: a side with more skin does not pull it over.
		at = {.5*(mean.x+.5*(lo.x+hi.x)), y, .5*(mean.z+.5*(lo.z+hi.z))}
		append(&column, Slab{at, max(hi.x-lo.x, hi.z-lo.z)})
	}
	// A wing held down is as tall as a leg, but far wider.
	if len(column) < SLABS*2/3 || off > on/2 {
		return
	}

	// The shaft begins over the foot, where the column is no wider than it is
	// for most of its way.
	shaft := max(f32)
	for k in 3 ..< len(column)*2/3 {
		shaft = min(shaft, max(column[k-1].wide, column[k].wide, column[k+1].wide))
	}
	ankle := 0
	for ankle < len(column)/4 && column[ankle].wide > 1.5*shaft {
		ankle += 1
	}
	line := make([][3]f32, len(column)-ankle, context.temp_allocator)
	for &p, k in line {
		p = column[ankle+k].at
	}
	leg.foot, leg.hip = line[0], line[len(line)-1]
	leg.hock, leg.knee = strider_bends(line)
	if ahead := tip-leg.foot.z; ahead > max(.03*height, 1.5*g.cs) {
		leg.toe, leg.has_toe = {.5*(leg.foot.x+sole.x), .5*(low+min(leg.foot.y, sole.y)), leg.foot.z+.45*ahead}, true
	}
	return leg, true
}

// The two joints of a leg between its foot and its hip: the corners of the three
// straight pieces that follow its middle best. Where it is straight the joints are
// where most such legs have them.
@(private = "file")
strider_bends :: proc(line: [][3]f32) -> (hock, knee: [3]f32) {
	n := len(line)
	// How far off a straight piece between two of them the others are, squared.
	off :: proc(line: [][3]f32, a, b: int) -> (sum: f32) {
		way := line[b]-line[a]
		length := max(rig_length_sq(way), 1e-12)
		for p in line[a:b] {
			d := p - line[a]
			sum += rig_length_sq(d-way*(rig_dot(d, way)/length))
		}
		return
	}
	foot, hip := line[0], line[n-1]
	length := rig_distance(foot, hip)
	allowed := (.02*length)*(.02*length)*f32(n)
	along :: proc(line: [][3]f32, t: f32) -> [3]f32 {
		at := t*f32(len(line)-1)
		k := min(int(at), len(line)-2)
		return rig_lerp(line[k], line[k+1], at-f32(k))
	}
	if off(line, 0, n-1) < allowed {
		return along(line, .38), along(line, .72)
	}
	least := max(2, n/8)
	one, best := -1, max(f32)
	for k in least ..< n-least {
		if sum := off(line, 0, k)+off(line, k, n-1); sum < best {
			one, best = k, sum
		}
	}
	if best < allowed*.3 {
		bend := line[one]
		if straight := rig_lerp(foot, hip, rig_dot(bend-foot, hip-foot)/max(rig_length_sq(hip-foot), 1e-12)); bend.z < straight.z {
			return bend, along(line, .5*(f32(one)/f32(n-1)+1))
		}
		return along(line, .5*f32(one)/f32(n-1)), bend
	}
	low, high := n/3, 2*n/3
	best = max(f32)
	for i in least ..< n-2*least {
		for k in i+least ..< n-least {
			if sum := off(line, 0, i)+off(line, i, k)+off(line, k, n-1); sum < best {
				low, high, best = i, k, sum
			}
		}
	}
	return line[low], line[high]
}

@(private)
vert_rig_strider :: proc(g: ^Vert_Grid, b: Strider) -> []Rig_Bone {
	s := g.s
	rear, front := b.back[0], b.back[len(b.back)-1]
	on_back :: proc(b: Strider, z: f32) -> [3]f32 {
		for p, i in b.back[1:] {
			if z <= p.z {
				from := b.back[i]
				return rig_lerp(from, p, clamp((z-from.z)/max(p.z-from.z, 1e-6), 0, 1))
			}
		}
		return b.back[len(b.back)-1]
	}
	hips := clamp(.5*(b.legs[0].hip.z+b.legs[1].hip.z), rear.z, rear.z+.7*(front.z-rear.z))
	pelvis := on_back(b, hips-.2*(hips-rear.z))
	// A neck as thick as the body seems a part of it: what goes on far before
	// the legs is neck all the same.
	chest := on_back(b, min(pelvis.z+.8*(front.z-pelvis.z), hips+2*b.round))
	torso := max(rig_distance(pelvis, chest), 2.5*g.cs)
	least := max(.015*max(torso, g.ext.y), .6*g.cs)

	bones := make([dynamic]Rig_Bone, 0, 36)
	root := vert_add_bone(g, &bones, "pelvis", -1, pelvis, least)
	parent := root
	for k in 1 ..= 2 {
		parent = vert_add_bone(g, &bones, fmt.tprintf("spine_%02d", k), parent, on_back(b, math.lerp(pelvis.z, chest.z, f32(k)/3)), least)
	}
	ribs := vert_add_bone(g, &bones, "chest", parent, chest, least)
	parent = ribs
	thick := clamp(int((front.z-chest.z)/(1.5*b.round)), 0, 2)
	for k in 1 ..= thick {
		parent = vert_add_bone(g, &bones, fmt.tprintf("neck_%02d", k), parent, on_back(b, math.lerp(chest.z, front.z, f32(k)/f32(thick+1))), least)
	}
	for p, k in b.neck {
		parent = vert_add_bone(g, &bones, fmt.tprintf("neck_%02d", thick+k+1), parent, p, least)
	}
	vert_add_bone(g, &bones, "head", parent, b.head, least)
	suffixes := [2]string{"L", "R"}
	for leg, side in b.legs {
		at := vert_add_bone(g, &bones, fmt.tprintf("thigh_%s", suffixes[side]), root, leg.hip, least)
		at = vert_add_bone(g, &bones, fmt.tprintf("shin_%s", suffixes[side]), at, leg.knee, least)
		at = vert_add_bone(g, &bones, fmt.tprintf("hock_%s", suffixes[side]), at, leg.hock, least)
		at = vert_add_bone(g, &bones, fmt.tprintf("foot_%s", suffixes[side]), at, leg.foot, least)
		if leg.has_toe {
			vert_add_bone(g, &bones, fmt.tprintf("toe_%s", suffixes[side]), at, leg.toe, least)
		}
	}
	wings, arms: [2][]bool
	armed := true
	for &mask, side in wings {
		out :: proc(s: Creature_Shape, p: [3]f32, side: int) -> f32 {
			return side == 0 ? p.x-s.mid : s.mid-p.x
		}
		mask = make([]bool, len(s.points), context.temp_allocator)
		hang := make([]bool, len(s.points), context.temp_allocator)
		for p, i in s.points {
			if b.used[i] || ragdoll_segment_distance(p, b.legs[side].hip, b.legs[side].knee) < b.round {
				continue
			}
			dx := out(s, p, side)
			mask[i] = dx > .9*b.round
			hang[i] = dx > .2*b.round && p.z > hips+b.round
		}
		// Short arms hang before the legs, below the body and no farther out.
		arms[side] = make([]bool, len(s.points), context.temp_allocator)
		found := false
		for c in vert_components(g, hang, 2) {
			far := side == 0 ? c.max_p.x-s.mid : s.mid-c.min_p.x
			if len(c.pts) >= 8 && far < 1.3*b.round && c.min_p.y < chest.y-1.2*b.round && rig_length(c.max_p-c.min_p) > .5*b.round {
				vert_mark_cluster(arms[side], c)
				found = true
			}
		}
		armed &&= found
	}
	if armed {
		wings = arms
	}
	vert_emit_wings(g, &bones, ribs, chest, b.round, torso, least, wings, true)
	parent = root
	for p, k in b.tail {
		parent = vert_add_bone(g, &bones, fmt.tprintf("tail_%02d", k+1), parent, p, least)
	}
	return bones[:]
}
