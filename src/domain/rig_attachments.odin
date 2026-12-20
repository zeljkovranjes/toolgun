package domain

import "core:fmt"
import "core:slice"

// A mesh index and, optionally, one of its material slots. Neither mesh nor
// material names are unique. Bone roles, unlike indices, survive regeneration.
Rig_Part :: struct {
	mesh: int,
	material: int, // -1: entire mesh
}

Rig_Attachment :: struct {
	part: Rig_Part,
	role: string,
	offset: [3]f32, // bind-space centimetres, before posing
}

// A vertex shared by two materials has only one set of weights. Leave the
// seam alone rather than pulling the neighbouring surface along with it.
rig_part_vertices :: proc(c: ^Rig_Character, part: Rig_Part, allocator := context.allocator) -> (vertices: []bool, count, shared: int) {
	if part.mesh < 0 || part.mesh >= len(c.meshes) || part.material < -1 || part.material >= len(c.materials) {
		return
	}
	m := c.meshes[part.mesh]
	if part.material == -1 {
		return nil, len(m.vertices), 0
	}
	vertices = make([]bool, len(m.vertices), allocator)
	other := make([]bool, len(m.vertices), context.temp_allocator)
	for material, i in m.triangle_materials {
		mask := int(material) == part.material ? vertices : other
		for v in m.triangles[3 * i:3 * i + 3] {
			mask[v] = true
		}
	}
	for &on, v in vertices {
		if on && other[v] {
			on = false
			shared += 1
		}
		if on {
			count += 1
		}
	}
	return
}

// Only the changed meshes need new row tables. The untouched generated rig
// stays available for undo. Apply the entire plan or nothing, including on
// a profile change that removed the requested joint.
rig_attach_parts :: proc(c: ^Rig_Character, base: ^Rig_Generated, fixes: []Rig_Attachment, allocator := context.allocator) -> (^Rig_Generated, string) {
	if len(fixes) == 0 {
		return base, ""
	}
	context.allocator = allocator
	out := new(Rig_Generated)
	out^ = base^
	out.weights = slice.clone(base.weights)
	for fix, i in fixes {
		p := fix.part
		bone := rig_bone_of_role(base, fix.role)
		if fix.role != "" && (bone < 0 || !base.bones[bone].deform) {
			return base, fmt.aprintf("%s is not a skinning bone on this rig. Choose another bone.", fix.role)
		}
		mask, count, _ := rig_part_vertices(c, p, context.temp_allocator)
		if count == 0 {
			return base, "This part has no separate vertices. Choose a different mesh or material."
		}
		for prior in fixes[:i] {
			if prior.part.mesh == p.mesh && (prior.part.material == p.material || p.material == -1 || prior.part.material == -1) {
				return base, "Remove the overlapping attachment first."
			}
		}
		if !rig_finite(fix.offset) || fix.role == "" && fix.offset == {} {
			return base, "Choose a bone or a finite part offset."
		}
		if fix.offset != {} {
			if out.adjusted == nil {
				out.adjusted = new(Rig_Character)
				out.adjusted^ = c^
				out.adjusted.meshes = slice.clone(c.meshes)
			}
			m := &out.adjusted.meshes[p.mesh]
			if raw_data(m.vertices) == raw_data(c.meshes[p.mesh].vertices) {
				m.vertices = slice.clone(m.vertices)
			}
			for &point, v in m.vertices {
				if mask == nil || mask[v] {
					point += fix.offset
				}
			}
		}
		if fix.role == "" {
			continue
		}
		if raw_data(out.weights[p.mesh]) == raw_data(base.weights[p.mesh]) {
			out.weights[p.mesh] = slice.clone(base.weights[p.mesh])
		}
		// One immutable influence per part, as with the rigid source rows.
		row := make([]Rig_Influence, 1)
		row[0] = {i32(bone), 1}
		for &weights, v in out.weights[p.mesh] {
			if mask == nil || mask[v] {
				weights = row
			}
		}
	}
	out.report.issues = make([dynamic]Rig_Validation_Issue, 0, len(base.report.issues) + 1)
	append(&out.report.issues, ..base.report.issues[:])
	add_issue(&out.report, "manual-attachments", "Manual attachments applied after rig checks. Bend the affected bones in Test before exporting.", false)
	return out, ""
}
