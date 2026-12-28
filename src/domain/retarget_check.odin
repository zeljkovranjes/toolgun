package domain

import "core:math"
import "core:math/linalg"

// The texture and deformity check: each mesh part with its material and the
// textures it wants, found or not, and its bounds skinned at rest against its
// bounds in the file's bind pose.

// What became of a texture a material wants.
Texture_State :: enum u8 {
	// The material wants no such texture.
	None,
	Found,
	// In the model file itself (a GLB's images, an FBX's embedded media).
	Embedded,
	// Made from the material's values (an eye shader's iris).
	Procedural,
	Missing,
	// Found but not a picture the reader decodes.
	Undecodable,
}

Texture_Use :: struct {
	// The path as the material wrote it, and the file it was found as.
	written: string,
	file:    string,
	state:   Texture_State,
}

// A material's file and the textures it wants.
Material_Report :: struct {
	// The .vmat it was read from, and the asset path that led to it; "" for a
	// material inside the model file.
	file:   string,
	asset:  string,
	shader: string,
	color:  Texture_Use,
	alpha:  Texture_Use,
}

Part_Problem :: enum u8 {
	// The file gives the part no material: drawn in the preview's plain colour.
	No_Material,
	Color_Missing,
	Color_Undecodable,
	Alpha_Missing,
	Alpha_Undecodable,
	// Skinning at rest moves vertices far from where the file's bind pose has them.
	Deformed,
	// Skinned vertices with no weight or a bone that does not exist.
	Unweighted,
	Bad_Joint,
	// Positions that are not numbers.
	Not_Finite,
}

// Problems that are the file's choice rather than a fault.
PART_NOTICES :: bit_set[Part_Problem]{.No_Material}

// How far skinning at rest may move a vertex from its bind pose, as a
// fraction of its part's size, and how much the part's size may change.
DEFORMATION_LIMIT :: 0.05
BOUNDS_LIMIT :: 0.05

Part_Check :: struct {
	mesh:        int,
	part:        int,
	material:    int,
	triangles:   int,
	// Bounds skinned at rest (as the preview draws the rest) and in the
	// file's bind pose, each vertex carried by its strongest bone alone.
	rest_lo:     [3]f32,
	rest_hi:     [3]f32,
	bind_lo:     [3]f32,
	bind_hi:     [3]f32,
	// The farthest skinning moves a vertex from its bind pose, over the
	// part's diagonal.
	deformation: f32,
	unweighted:  int,
	bad_joints:  int,
	non_finite:  int,
	problems:    bit_set[Part_Problem],
}

part_failed :: proc(p: Part_Check) -> bool {
	return p.problems - PART_NOTICES != {}
}

// Checks every part of every mesh (a mesh without parts is one part).
check_parts :: proc(meshes: []Mesh, materials: []Material, reports: []Material_Report, bone_count: int, allocator := context.allocator) -> []Part_Check {
	count, most := 0, 0
	for mesh in meshes {
		count += max(len(mesh.parts), 1)
		most = max(most, len(mesh.positions))
	}
	checks := make([]Part_Check, count, allocator)
	all_seen := make([]bool, most, context.temp_allocator)
	k := 0
	for mesh, m in meshes {
		seen := all_seen[:len(mesh.positions)]
		parts := mesh.parts
		whole := [1]Mesh_Part{{first = 0, count = len(mesh.indices), material = -1}}
		if len(parts) == 0 {
			parts = whole[:]
		}
		for part, p in parts {
			c := &checks[k]
			k += 1
			c.mesh, c.part, c.material = m, p, part.material
			check_part(c, mesh, part, bone_count, seen)
			if part.material < 0 || part.material >= len(materials) {
				c.problems += {.No_Material}
				continue
			}
			if part.material < len(reports) {
				r := reports[part.material]
				#partial switch r.color.state {
				case .Missing:
					c.problems += {.Color_Missing}
				case .Undecodable:
					c.problems += {.Color_Undecodable}
				}
				#partial switch r.alpha.state {
				case .Missing:
					c.problems += {.Alpha_Missing}
				case .Undecodable:
					c.problems += {.Alpha_Undecodable}
				}
			}
		}
	}
	return checks
}

@(private = "file")
check_part :: proc(c: ^Part_Check, mesh: Mesh, part: Mesh_Part, bone_count: int, seen: []bool) {
	big := max(f32)
	c.rest_lo, c.rest_hi = {big, big, big}, {-big, -big, -big}
	c.bind_lo, c.bind_hi = c.rest_lo, c.rest_hi
	slice_fill(seen, false)
	last := min(part.first + part.count, len(mesh.indices))
	c.triangles = max(last - part.first, 0) / 3
	skinned := len(mesh.joints) == len(mesh.positions) && len(mesh.weights) == len(mesh.positions)
	has_bind := len(mesh.bind_positions) == len(mesh.positions)
	for i in part.first ..< last {
		v := int(mesh.indices[i])
		if v >= len(mesh.positions) || seen[v] {
			continue
		}
		seen[v] = true
		p := mesh.positions[v]
		if !finite(p) {
			c.non_finite += 1
			continue
		}
		b := has_bind ? mesh.bind_positions[v] : p
		c.rest_lo, c.rest_hi = linalg.min(c.rest_lo, p), linalg.max(c.rest_hi, p)
		c.bind_lo, c.bind_hi = linalg.min(c.bind_lo, b), linalg.max(c.bind_hi, b)
		if skinned {
			w := mesh.weights[v]
			if w[0] + w[1] + w[2] + w[3] <= 0 {
				c.unweighted += 1
			}
			for j in 0 ..< 4 {
				if w[j] > 0 && int(mesh.joints[v][j]) >= bone_count {
					c.bad_joints += 1
					break
				}
			}
		}
	}
	if c.rest_lo.x > c.rest_hi.x {
		c.rest_lo, c.rest_hi, c.bind_lo, c.bind_hi = {}, {}, {}, {}
	}
	diagonal := max(linalg.length(c.bind_hi - c.bind_lo), 1e-6)
	if has_bind {
		moved: f32
		for i in part.first ..< last {
			v := int(mesh.indices[i])
			if v < len(mesh.positions) {
				moved = max(moved, linalg.length(mesh.positions[v] - mesh.bind_positions[v]))
			}
		}
		c.deformation = moved / diagonal
	}
	grown := abs(linalg.length(c.rest_hi - c.rest_lo) - diagonal) / diagonal
	if c.deformation > DEFORMATION_LIMIT || grown > BOUNDS_LIMIT {
		c.problems += {.Deformed}
	}
	if c.unweighted > 0 {
		c.problems += {.Unweighted}
	}
	if c.bad_joints > 0 {
		c.problems += {.Bad_Joint}
	}
	if c.non_finite > 0 {
		c.problems += {.Not_Finite}
	}
}

@(private = "file")
finite :: proc(p: [3]f32) -> bool {
	return !math.is_nan(p.x) && !math.is_nan(p.y) && !math.is_nan(p.z) && !math.is_inf(p.x) && !math.is_inf(p.y) && !math.is_inf(p.z)
}

@(private = "file")
slice_fill :: proc(s: []bool, v: bool) {
	for &x in s {
		x = v
	}
}
