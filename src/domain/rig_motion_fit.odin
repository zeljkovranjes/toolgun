package domain

import "core:math"
import "core:math/linalg"

// A vertex skinned to joint j moves by the sum of all the rotated links
// from the root to j, plus its rotated offset from j. Collecting terms by
// joint gives p(v) = root + sum_i R_i * lever(v,i). This is linear in the
// *world* rotations (relative to bind), even for blended skin weights.
// No free translations except the root: bone lengths cannot drift.
@(private = "file")
Motion_Term :: struct {
	bone: int,
	lever: [3]f64,
}

@(private = "file")
Fit_Matrix :: matrix[3,3]f64

Motion_Fit :: struct {
	rig: ^Rig_Generated,
	character: ^Rig_Character,
	skeleton: Skeleton,
	points: int,
	span: f32,
	motions: []Rig_Bone_Motion,
	samples: []int,
	terms: [][]Motion_Term,
	mean: [][3]f64,
	gram, covariance, rotations, prior: []Fit_Matrix,
	previous: [][3]f64,
}

@(private = "file")
fit_outer :: #force_inline proc "contextless" (a,b: [3]f64) -> Fit_Matrix {
	return {a.x*b.x,a.x*b.y,a.x*b.z, a.y*b.x,a.y*b.y,a.y*b.z, a.z*b.x,a.z*b.y,a.z*b.z}
}

// Branches touching in a single rest pose (e.g. a curled tail against
// a leg) can make the medial skeleton fork in the wrong place. Track a
// patch near each joint. A link that would need to stretch extensively
// can instead fork at a more consistent ancestor, never another limb.
// Only for generic branches: named anatomical chains must stay intact.
rig_motion_branch_parents :: proc(c: ^Rig_Character, rig: ^Rig_Generated, poses: []Motion_Sample) {
	size := rig_character_maximum(c)-rig_character_minimum(c)
	span := max(size.x,size.y,size.z)
	n := len(poses)
	tracks := make([][3]f32,n*len(rig.bones),context.temp_allocator)
	for b,i in rig.bones {
		distances: [12]f32
		indices: [12]int
		count,at := 0,0
		for mesh in c.meshes {
			for p in mesh.vertices {
				index := at
				at += 1
				d := rig_length_sq(b.position-p)
				if count == len(indices) && d >= distances[count-1] {continue}
				k := min(count,len(indices)-1)
				for k > 0 && d < distances[k-1] {
					distances[k],indices[k] = distances[k-1],indices[k-1]
					k -= 1
				}
				indices[k],distances[k] = index,d
				count = min(count+1,len(indices))
			}
		}
		for pose,f in poses {
			for v in indices[:count] {tracks[i*n+f] += pose.points[v]}
			tracks[i*n+f] /= f32(count)
		}
	}
	for &b,i in rig.bones {
		if b.parent < 0 {continue}
		parent := b.parent
		best,original := math.INF_F32,f32(0)
		for j := parent; j >= 0; j = rig.bones[j].parent {
			length := rig_distance(b.position,rig.bones[j].position)
			e: f32
			for f in 0 ..< n {
				diff := rig_distance(tracks[i*n+f],tracks[j*n+f])-length
				e += diff*diff
			}
			cost := math.sqrt(e/f32(n)) + .04*length
			if j == b.parent {
				original = cost
				if original < .04*span {break}
			}
			if cost < best {best,parent = cost,j}
		}
		if best < .5*original {b.parent = parent}
	}
}

// Input is a validated binding with parents before children. The normal
// equations and the per-joint lever arms depend only on that binding.
rig_motion_fit :: proc(c: ^Rig_Character, rig: ^Rig_Generated) -> (s: Motion_Fit) {
	n := len(rig.bones)
	s.rig, s.character = rig, c
	s.skeleton = {bones = make([]Bone,n), up_axis = .Y, unit_meters = .01, unit_stated = true}
	s.motions = make([]Rig_Bone_Motion,n)
	s.rotations = make([]Fit_Matrix,n)
	s.prior = make([]Fit_Matrix,n)
	s.covariance = make([]Fit_Matrix,n)
	s.mean = make([][3]f64,n)
	s.gram = make([]Fit_Matrix,n*n)
	for b,i in rig.bones {
		p,q := rig_bone_local(rig,i)
		s.skeleton.bones[i] = {name = b.name, parent = b.parent, rest = {p,q,{1,1,1}}}
		s.rotations[i] = 1
		s.motions[i].bind = b.position
	}
	for m in c.meshes {s.points += len(m.vertices)}
	extent := rig_character_maximum(c) - rig_character_minimum(c)
	s.span = max(extent.x,extent.y,extent.z)
	// Bound the iterative solve cost on dense reconstructions. Validation
	// below still evaluates every vertex, including those outside this set.
	count := min(s.points, 8192)
	s.samples = make([]int,count)
	s.previous = make([][3]f64,count)
	s.terms = make([][]Motion_Term,count)
	levers := make([][3]f64,n,context.temp_allocator)
	active := make([]int,n,context.temp_allocator)
	seen := make([]int,n,context.temp_allocator)
	part,base := 0,0
	for &index,k in s.samples {
		index = (2*k+1)*s.points/(2*count)
		for index >= base + len(c.meshes[part].vertices) {
			base += len(c.meshes[part].vertices)
			part += 1
		}
		p := c.meshes[part].vertices[index-base]
		s.previous[k] = linalg.to_f64(p)
		used := 0
		for w in rig.weights[part][index-base] {
			end := p
			for i := int(w.bone); i >= 0; i = rig.bones[i].parent {
				if seen[i] != k+1 {
					active[used] = i
					used += 1
					seen[i] = k+1
					levers[i] = {}
				}
				levers[i] += f64(w.weight)*linalg.to_f64(end-rig.bones[i].position)
				end = rig.bones[i].position
			}
		}
		s.terms[k] = make([]Motion_Term,used)
		for i,a in active[:used] {
			s.terms[k][a] = {i,levers[i]}
			s.mean[i] += levers[i]
			for j in active[:used] {
				s.gram[i*n+j] += fit_outer(levers[i],levers[j])
			}
		}
	}
	// Analytically eliminate the root position by centering the data.
	for &v in s.mean {v /= f64(count)}
	for x,i in s.mean {
		for y,j in s.mean {s.gram[i*n+j] -= f64(count)*fit_outer(x,y)}
	}
	return
}

// Block coordinate descent on SO(3). Each joint update is the exact
// least-squares rotation against the residual after all other joints.
// Transport the previous pose by the best whole-body rotation first;
// weakly observed twists stay close to this pose rather than flipping.
rig_motion_frame :: proc(s: ^Motion_Fit, target: [][3]f32) {
	n := len(s.rotations)
	center,old: [3]f64
	transport: Fit_Matrix
	for &v in s.covariance {v = {}}
	for index,k in s.samples {
		y := linalg.to_f64(target[index])
		center += y
		old += s.previous[k]
		transport += fit_outer(s.previous[k],y)
		s.previous[k] = y
		for x in s.terms[k] {s.covariance[x.bone] += fit_outer(x.lever,y)}
	}
	transport = rotation_from_covariance(transport-fit_outer(old,center/f64(len(s.samples))))
	for &r,i in s.rotations {
		s.covariance[i] -= fit_outer(s.mean[i],center)
		r = transport*r
		s.prior[i] = r
	}
	for pass in 0 ..< 32 {
		change: f64
		for step in 0 ..< n {
			i := pass%2 == 0 ? step : n-1-step
			g := s.gram[i*n:][:n]
			energy := g[i][0,0]+g[i][1,1]+g[i][2,2]
			if energy <= 1e-12 {continue}
			m := s.covariance[i] + (energy*0.00015)*linalg.transpose(s.prior[i])
			for r,j in s.rotations {
				if i != j {m -= g[j]*linalg.transpose(r)}
			}
			r := rotation_from_covariance(m)
			d := r-s.rotations[i]
			for a in 0 ..< 3 {
				for b in 0 ..< 3 {change = max(change,abs(d[a,b]))}
			}
			s.rotations[i] = r
		}
		if change < 1e-5 {break}
	}
	root := center/f64(len(s.samples))
	for r,i in s.rotations {root -= r*s.mean[i]}
	for b,i in s.rig.bones {
		m := &s.motions[i]
		m.position = linalg.to_f32(root)
		if b.parent >= 0 {
			parent := s.motions[b.parent]
			m.position = parent.position + rig_rotate(parent.rotation,b.position-parent.bind)
			if s.gram[i*n+i] == {} {s.rotations[i] = s.rotations[b.parent]}
		}
		q := linalg.quaternion_from_matrix3_f64(s.rotations[i])
		m.rotation = rig_q_normalize(rig_quat(f32(q.x),f32(q.y),f32(q.z),f32(q.w)))
	}
}

// Convert model-space skin motion into local animation on the actual
// oriented bind skeleton. Keep quaternion signs continuous across frames.
rig_motion_key :: proc(s: ^Motion_Fit, clip: ^Clip, frame: int) {
	for b,i in s.rig.bones {
		at := frame*clip.bone_count+i
		t := s.motions[i].position
		q := s.motions[i].rotation*b.rotation
		if b.parent >= 0 {
			t = s.skeleton.bones[i].rest.translation
			q = conj(s.motions[b.parent].rotation*s.rig.bones[b.parent].rotation)*q
		}
		if frame > 0 && rig_q_dot(q,clip.rotations[at-clip.bone_count]) < 0 {q = -q}
		clip.translations[at], clip.rotations[at] = t,rig_q_normalize(q)
	}
}

rig_motion_error :: proc(s: ^Motion_Fit, target: [][3]f32) -> (squared: f64, worst: f32) {
	at := 0
	for m,p in s.character.meshes {
		for v,i in m.vertices {
			d := rig_skin_point(s.motions,v,s.rig.weights[p][i]) - target[at]
			e := rig_length_sq(d)
			squared += f64(e)
			worst = max(worst,e)
			at += 1
		}
	}
	return squared, math.sqrt(worst)
}
