package domain

import "base:runtime"

Motion_Sample :: struct {
	points: [][3]f32,
	motions: []Rig_Bone_Motion,
}

// A bind pose alone can't tell which side of a crease should follow the
// bending joint. Transfer weight only between the original influences and
// their direct neighbours. The same non-negative row must fit every pose.
rig_motion_refine :: proc(s: ^Motion_Fit, poses: []Motion_Sample, output: runtime.Allocator) {
	bones := s.rig.bones
	limit := min(4,s.rig.profile.maximum_influences)
	n := len(poses)
	ids := make([]int,len(bones))
	delta := make([][3]f32,len(bones)*n)
	residual := make([][3]f32,n)
	weights := make([]f32,len(bones))
	// Keep the geometric prior for sub-millimetre differences on a metre
	// model, and for joints that barely moved in the calibration frames.
	threshold := s.span*s.span*f32(n)*1e-6
	at := 0
	for mesh,part in s.character.meshes {
		storage := make([]Rig_Influence,limit*len(mesh.vertices),output)
		for p,v in mesh.vertices {
			row := s.rig.weights[part][v]
			index := at
			at += 1
			if len(row) > limit {continue}
			loss: f32
			for pose,k in poses {
				residual[k] = pose.points[index] - rig_skin_point(pose.motions,p,row)
				loss += rig_length_sq(residual[k])
			}
			if loss <= threshold {continue}
			count := 0
			for b,i in bones {
				adjacent := false
				weight: f32
				for w in row {
					j := int(w.bone)
					if i == j {weight = w.weight}
					if b.parent == j || bones[j].parent == i {adjacent = true}
				}
				if weight == 0 && (!adjacent || !b.deform) {continue}
				ids[count],weights[count] = i,weight
				for pose,k in poses {
					m := pose.motions[i]
					delta[count*n+k] = m.position + rig_rotate(m.rotation,p-m.bind)
				}
				count += 1
			}
			// Exact line search on each simplex edge. If all slots are in
			// use, a new influence must completely replace an existing one.
			used := len(row)
			for _ in 0 ..< 8 {
				gain,amount := threshold*.01,f32(0)
				from,to := -1,-1
				for w,i in weights[:count] {
					if w <= 0 {continue}
					for other,j in weights[:count] {
						if i == j {continue}
						slope,curve := f32(0),threshold
						for d,k in residual {
							direction := delta[j*n+k]-delta[i*n+k]
							slope += rig_dot(d,direction)
							curve += rig_length_sq(direction)
						}
						if slope <= 0 {continue}
						t := other == 0 && used == limit ? w : min(w,slope/curve)
						if improvement := t*(2*slope-t*curve); improvement > gain {
							gain,amount,from,to = improvement,t,i,j
						}
					}
				}
				if from < 0 {break}
				if weights[to] == 0 {used += 1}
				weights[from] -= amount
				weights[to] += amount
				if weights[from] == 0 {used -= 1}
				for &d,k in residual {d -= amount*(delta[to*n+k]-delta[from*n+k])}
			}
			out := storage[v*limit:][:used]
			written := 0
			for w,k in weights[:count] {
				if w <= 0 {continue}
				i := written
				for i > 0 && out[i-1].weight < w {
					out[i] = out[i-1]
					i -= 1
				}
				out[i] = {i32(ids[k]),w}
				written += 1
			}
			// A sequence of f32 transfers can leave a single weight one
			// ulp above 1. Reconstruct the largest from the other slots.
			remainder := f64(1)
			for w in out[1:] {remainder -= f64(w.weight)}
			out[0].weight = f32(remainder)
			s.rig.weights[part][v] = out
		}
	}
}
