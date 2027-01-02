package domain

import "base:runtime"
import "core:math"

// Rigger's importers have already converted file units and up axes. Don't
// reinterpret the longest dimension of a tail or wingspan as the up axis.
Creature_Facing :: enum u8 {Auto, Pos_Z, Neg_Z, Pos_X, Neg_X}
CREATURE_FACING_IDS := [Creature_Facing]string{.Auto = "auto", .Pos_Z = "+z", .Neg_Z = "-z", .Pos_X = "+x", .Neg_X = "-x"}

@(private)
Creature_Shape :: struct {
	points: [][3]f32,
	lo, hi: [3]f32,
	mid: f32,
}

// Shape fitting ignores hidden alternates, but the final skin covers them.
@(private)
creature_bounds :: proc(c: ^Rig_Character) -> (lo, hi: [3]f32, visible: bool) {
	for m in c.meshes {
		if !m.hidden && len(m.triangles) > 0 {
			visible = true
			break
		}
	}
	lo = {math.INF_F32, math.INF_F32, math.INF_F32}
	hi = -lo
	for m in c.meshes {
		if visible && m.hidden {
			continue
		}
		for index in m.triangles {
			p := m.vertices[index]
			lo, hi = rig_vmin(lo, p), rig_vmax(hi, p)
		}
	}
	return
}

// Compare mirrored occupancy around X and Z, not just the bounding box.
// A winged animal is usually wider than it is long; a dog is the opposite.
@(private)
creature_facing :: proc(c: ^Rig_Character, kind: Creature_Kind) -> Creature_Facing {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	lo, hi, visible := creature_bounds(c)
	size := hi - lo
	span := max(size.x, size.y, size.z)
	if !rig_finite(size) || span < .001 {
		return .Pos_Z
	}
	N :: 64
	grid := make([]bool, N*N*N, context.temp_allocator)
	occupied := make([dynamic][3]int, context.temp_allocator)
	for m in c.meshes {
		if visible && m.hidden {
			continue
		}
		for v in m.vertices {
			p := (v - lo - size * .5) * (f32(N-2)/span)
			i := [3]int{int(p.x+32), int(p.y+32), int(p.z+32)}
			if min(i.x,i.y,i.z) < 0 || max(i.x,i.y,i.z) >= N {
				continue
			}
			k := i.x + N*(i.y + N*i.z)
			if !grid[k] {
				grid[k] = true
				append(&occupied, i)
			}
		}
	}
	best, axis := -1, 2
	for a in ([2]int{0, 2}) {
		for shift in -2 ..= 2 {
			score := 0
			for p in occupied {
				q := p
				q[a] = N-1-p[a]+shift
				if q[a] >= 0 && q[a] < N && grid[q.x + N*(q.y + N*q.z)] {
					score += 1
				}
			}
			if score > best {
				best, axis = score, 2-a
			}
		}
	}
	// Compare the elevated *body* to the span of the feet. A raised tail
	// can be taller than the head and have more vertices, but is narrow.
	// Use uniformly sampled surface area, not the file's vertex density.
	s, problem := creature_sample(c)
	if problem != "" {
		return .Pos_Z
	}
	if axis == 0 {
		for &p in s.points {
			p.x, p.z = p.z, p.x
		}
		s.lo.x, s.lo.z = s.lo.z, s.lo.x
		s.hi.x, s.hi.z = s.hi.z, s.hi.x
		s.mid = (s.lo.x+s.hi.x)*.5
	}
	d := s.hi - s.lo
	if min(d.x,d.y,d.z) <= 0 {
		return .Pos_Z
	}
	evidence := creature_support(s)
	moment: f32
	raised, count := f32(0), 0
	end_sum, end_sq: [2]f32
	end_count: [2]int
	core_z: [2]f32
	core_count: [2]int
	for p in s.points {
		x, y, z := abs(p.x-s.mid)/d.x, (p.y-s.lo.y)/d.y, (p.z-s.lo.z)/d.z
		u := z*2-1
		if x < .15 && (y > .24 && y < .4 || y > .55 && y < .8) {
			band := y > .5 ? 1 : 0
			core_z[band] += z
			core_count[band] += 1
		}
		moment += u*max(0,abs(u)-.32)*(.35+1.3*y)
		if abs(u) > .68 {
			k := u > 0 ? 1 : 0
			end_sum[k] += y
			end_sq[k] += y*y
			end_count[k] += 1
		}
		if x > .095 && y > .54 {
			raised += z
			count += 1
		}
	}
	// What weighs a little more at one end says little: a big tail of feathers
	// is as heavy as a head on a long neck.
	sure := abs(moment) > .035*f32(len(s.points))
	// For a flying body the wings and membranes often trail behind
	// the chest. For a spider the largest lobe is the abdomen.
	if evidence.pairs >= 3 && !creature_stands_tall(d) || evidence.pairs == 1 && d.x > .7*d.z && d.y > .8*d.z && d.z > .7*d.x {
		moment = -moment
	} else if count > 0 && d.x < .68*d.z && d.y > .38*d.z {
		offset := raised/f32(count) - .5*(evidence.rear+evidence.front)
		if evidence.pairs == 2 && abs(offset) > .045 {
			moment, sure = offset, true
		} else if evidence.pairs == 1 && evidence.share < .06 {
			// One pair can be airborne. A compact muzzle is a better
			// direction cue than the height of the raised hindquarters.
			variance: [2]f32
			for &v, i in variance {
				n := f32(max(1,end_count[i]))
				v = end_sq[i]/n - (end_sum[i]/n)*(end_sum[i]/n)
			}
			if min(end_count[0],end_count[1]) > len(s.points)/20 && abs(variance[0]-variance[1]) > .015 {
				moment, sure = variance[0]-variance[1], true
			}
		}
	}
	// On an upright, long-snouted flyer the wings can outweigh the
	// muzzle. Measure its forward projection relative to the hips,
	// discarding the outer wings and the horns above the skull.
	if evidence.pairs < 2 && d.x > .68*d.z && d.z > .45*d.x && d.y > .8*d.z && min(core_count.x,core_count.y) > 0 {
		offset := core_z.y/f32(core_count.y) - core_z.x/f32(core_count.x)
		if abs(offset) > .15 {
			moment, sure = offset, true
		}
	}
	// In flight, its wings spread and its feet off the ground, a head is round
	// and a tail is a flat fan.
	if evidence.pairs == 0 && d.x > 1.2*d.z && d.y < .5*d.z {
		n: [2]f32
		sum, squares: [2][2]f32
		for p in s.points {
			u := (p.z-s.lo.z)/d.z*2 - 1
			if abs(u) > .6 && abs(p.x-s.mid) < .15*d.x {
				k := u > 0 ? 1 : 0
				n[k] += 1
				sum[k] += p.xy
				squares[k] += p.xy*p.xy
			}
		}
		if min(n[0], n[1]) >= 12 {
			round: [2]f32
			for &r, k in round {
				spread := squares[k]/n[k] - (sum[k]/n[k])*(sum[k]/n[k])
				r = spread.y/max(spread.x, 1e-12)
			}
			if max(round[0], round[1]) > 2*min(round[0], round[1]) {
				moment, sure = round[1]-round[0], true
			}
		}
	}
	// A coil does not have a bilateral forward axis. Let the medial
	// solver decide which end is thicker without rotating the asset.
	if kind == .Auto && (d.y < .22*max(d.x,d.z) && min(d.x,d.z) > 1.5*d.y && evidence.share > .08 ||
	    evidence.share > .18 && evidence.pairs < 2) {
		return .Pos_Z
	}
	if axis == 0 {
		return moment < 0 ? .Neg_X : .Pos_X
	}
	// Files have a front, and it is only doubted for a good reason.
	return moment < 0 && sure ? .Neg_Z : .Pos_Z
}

// Voxelize triangles rather than counting vertices. Separate material seams,
// decimated legs, densely tessellated eyes and coincident coats then have the
// same influence as an equivalent continuous surface. One sample per cell.
@(private)
creature_sample :: proc(c: ^Rig_Character) -> (s: Creature_Shape, error: string) {
	visible: bool
	s.lo, s.hi, visible = creature_bounds(c)
	ext := s.hi - s.lo
	span := max(ext.x, ext.y, ext.z)
	if !rig_finite(ext) || span < .001 || !rig_finite_f(span*span) {
		return {}, "Creature detection needs a finite mesh with triangles."
	}
	N :: 104
	s.mid = s.lo.x + ext.x*.5
	scale := f32(N-1)/span
	used := make([]bool, N*N*N, context.temp_allocator)
	points := make([dynamic][3]f32, 0, 8192, context.temp_allocator)
	jobs := 0
	for m in c.meshes {
		if visible && m.hidden {
			continue
		}
		for t := 0; t < len(m.triangles); t += 3 {
			if t%768 == 0 && rig_cancelled() {
				return {}, RIG_CANCELLED
			}
			a, b, d := m.vertices[m.triangles[t]], m.vertices[m.triangles[t+1]], m.vertices[m.triangles[t+2]]
			ab, ad, bd := rig_distance_sq(a,b), rig_distance_sq(a,d), rig_distance_sq(b,d)
			// Span the shorter edge with each scanline on thin triangles.
			if ab < ad && ab < bd {
				a, d = d, a
			} else if ad < bd {
				a, b = b, a
			}
			rows := max(1, int(math.ceil(math.sqrt(max(ab, ad, bd))*scale*1.25)))
			cols := rig_distance(b,d)*scale*1.25
			jobs += rows*(int(cols)+2)
			if jobs > 100_000_000 {
				return {}, "Too many overlapping triangles. Simplify the detection mesh."
			}
			for row in 0 ..= rows {
				f := f32(row)/f32(rows)
				left, right := rig_lerp(a,b,f), rig_lerp(a,d,f)
				n := max(1, int(math.ceil(cols*f)))
				for i in 0 ..= n {
					p := rig_lerp(left,right,f32(i)/f32(n))
					v := (p-s.lo)*scale
					k := clamp(int(v.x+.5),0,N-1)+N*(clamp(int(v.y+.5),0,N-1)+N*clamp(int(v.z+.5),0,N-1))
					if !used[k] {
						used[k] = true
						append(&points, p)
					}
				}
			}
		}
	}
	if len(points) < 12 {
		return {}, "No usable surface for creature detection."
	}
	s.points = points[:]
	return
}

// A narrow body high over its legs. With many of them it is still no spider: it
// holds its head up as a horse does. By its width, height and length.
@(private)
creature_stands_tall :: proc(d: [3]f32) -> bool {
	return d.x <= .4*d.z && d.y >= .35*d.z
}

// Stations that reach the ground, in rear-to-front order. A thin tail
// dragged along the midline is not a foot. Ignore tiny detached islands.
@(private)
Creature_Support :: struct {
	pairs: int,
	rear, front: f32,
	share: f32,
}

@(private)
creature_support :: proc(s: Creature_Shape) -> (out: Creature_Support) {
	BINS :: 32
	bins: [BINS]int
	zsum: [BINS]f32
	d := s.hi-s.lo
	total := 0
	for p in s.points {
		if p.y > s.lo.y + .14*d.y || abs(p.x-s.mid) < .05*d.x {
			continue
		}
		z := (p.z-s.lo.z)/max(.0001,d.z)
		i := clamp(int(z*BINS),0,BINS-1)
		bins[i] += 1
		zsum[i] += z
		total += 1
	}
	out.share = f32(total)/f32(len(s.points))
	n, sum := 0, f32(0)
	for count, i in bins {
		n += count
		sum += zsum[i]
		if count > 0 && i != BINS-1 {
			continue
		}
		if n > total/20 && n >= 3 {
			out.front = sum/f32(n)
			if out.pairs == 0 {
				out.rear = out.front
			}
			out.pairs += 1
		}
		n, sum = 0, 0
	}
	return
}

@(private)
creature_classify :: proc(s: Creature_Shape) -> Creature_Kind {
	kind := creature_classify_spread(s)
	// Two legs under a level body with a neck before it are a bird's, folded
	// wings or none.
	if kind == .Generic && creature_strides(s) {
		return .Bird
	}
	return kind
}

@(private = "file")
creature_classify_spread :: proc(s: Creature_Shape) -> Creature_Kind {
	d := s.hi-s.lo
	w, h, l := d.x, d.y, d.z
	if min(w,h,l) < .0001 {
		return .Generic
	}
	feet := creature_support(s)
	// Project the ends of lateral appendages separately from their
	// shoulders. Wings occupy a thin band; two stacked arms do not.
	tips, raised, grounded := 0, 0, 0
	z_sum, z2, y_sum, y2 := f32(0), f32(0), f32(0), f32(0)
	upper, lower: [3]f32
	nu, nl := 0, 0
	for p in s.points {
		x, y, z := abs(p.x-s.mid)/w, (p.y-s.lo.y)/h, (p.z-s.lo.z)/l
		if y > .75 {
			upper += p
			nu += 1
		} else if y < .25 {
			lower += p
			nl += 1
		}
		if x < .34 {
			continue
		}
		tips += 1
		z_sum += z
		z2 += z*z
		y_sum += y
		y2 += y*y
		if y > .42 {
			raised += 1
		} else if y < .16 {
			grounded += 1
		}
	}
	n := f32(max(1,tips))
	thin := z2/n - (z_sum/n)*(z_sum/n) < .14*.14 && y2/n - (y_sum/n)*(y_sum/n) < .18*.18
	pairs := creature_leg_pairs(s)
	// Ground contact alone confuses raised forelegs and extra tusks
	// with walking limbs. Require agreement with the paired 3D traces.
	if pairs >= 3 && feet.pairs >= 3 && feet.share < .23 && h < .85*l {
		return feet.pairs >= 4 ? .Spider : .Insect
	}
	if w > .68*l && tips > 0 && (raised*4 > tips*3 || thin && grounded*10 < tips) {
		if h > .58*w && h > 1.18*l && l < .5*w {
			return thin && pairs <= 1 ? .Winged_Humanoid : .Generic
		}
		if (feet.pairs == 2 || pairs >= 2 || h > .8*w && l > .8*w) && l > .45*w {
			return .Dragon
		}
		return .Bird
	}
	if feet.pairs == 2 && l > .7*w && h > .24*l || pairs >= 2 && w < .64*l && h > .34*l {
		return .Quadruped
	}
	if pairs == 0 && (h < .22*max(l,w) && max(l,w) > 1.8*min(l,w) || max(l,w,h) > 2.5*min(l,w,h)) {
		return .Snake
	}
	if (pairs == 0 || pairs == 1 && feet.share > .16) && nu > 0 && nl > 0 {
		// A rearing or curled body may be almost as tall as long.
		bend := upper/f32(nu)-lower/f32(nl)
		if bend.x*bend.x + bend.z*bend.z > .12*max(l*l,w*w) {
			return .Snake
		}
	}
	return .Generic
}
