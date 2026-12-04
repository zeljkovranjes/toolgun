package main

import "core:mem/virtual"

import "../domain"

// Retarget Guard's Layer 2 (the skin contact deformer) on the previewed
// target: where its skin still touches itself after step 5, soft tissue is
// pressed in within its budget. It moves vertices, not bones, so an exported
// animation cannot carry it: the preview shows it on request only.
Skin_Contact :: struct {
	// The rig's mapping version it was built for, and whether that failed.
	version:  int,
	built:    bool,
	failed:   bool,
	deformer: ^domain.Guard_Deformer,
	// Each skinned vertex's place in the view's vertices; metres per unit.
	vertex:   []int,
	unit:     f32,
	// Posed vertices and normals in metres, and the displacement.
	v, n, out: []f32,
}

// Builds the deformer for a rig's skinned meshes (in the view's arena), once
// per mapping.
@(private = "file")
skin_contact_build :: proc(rig: ^Retarget_Rig) -> bool {
	view := &rig.view
	c := &view.contact
	if c.built && c.version == rig.version {
		return !c.failed
	}
	c^ = {built = true, version = rig.version, failed = true}
	if view.source == nil || view.stand_in {
		return false
	}
	context.allocator = virtual.arena_allocator(&view.arena)
	skeleton := view.source.skeleton
	unit := domain.guard_unit(skeleton, rig.profile.height)
	guard, _ := domain.guard_rig_make(skeleton, view.meshes, rig.mapping, unit)
	if !guard.ok {
		return false
	}
	// The skinned meshes' vertices, as guard_rig_make concatenates them.
	count := 0
	for m in view.meshes {
		if len(m.joints) == len(m.positions) && len(m.weights) == len(m.positions) && len(m.positions) > 0 {
			count += len(m.positions)
		}
	}
	c.vertex = make([]int, count)
	rest := make([][3]f32, count)
	faces := make([dynamic][3]int, 0, count * 2)
	parts := guard.character.mesh_part
	base, at := 0, 0
	for m in view.meshes {
		skinned := len(m.joints) == len(m.positions) && len(m.weights) == len(m.positions) && len(m.positions) > 0
		if skinned {
			for p, i in m.positions {
				c.vertex[at + i] = base + i
				rest[at + i] = p * f32(unit)
			}
			for t := 0; t + 2 < len(m.indices); t += 3 {
				f := [3]int{at + int(m.indices[t]), at + int(m.indices[t + 1]), at + int(m.indices[t + 2])}
				if parts[f[0]] >= 0 && parts[f[1]] >= 0 && parts[f[2]] >= 0 {
					append(&faces, f)
				}
			}
			at += len(m.positions)
		}
		base += len(m.positions)
	}
	for &p in parts {
		p = max(p, 0)
	}
	deformer, ok := domain.guard_deformer_make(rest, faces[:], parts, guard.character.mesh_soft, guard.character.pack.pairs, f32(domain.GUARD_SETTINGS.rho))
	if !ok {
		return false
	}
	c.deformer, c.unit = deformer, f32(unit)
	c.v = make([]f32, 3 * count)
	c.n = make([]f32, 3 * count)
	c.out = make([]f32, 3 * count)
	c.failed = false
	return true
}

// Presses the posed skin of a rig's view in where it touches itself.
skin_contact_apply :: proc(rig: ^Retarget_Rig) {
	if !skin_contact_build(rig) {
		return
	}
	view := &rig.view
	c := &view.contact
	for i, k in c.vertex {
		p, n := view.positions[i] * c.unit, view.normals[i]
		c.v[3 * k], c.v[3 * k + 1], c.v[3 * k + 2] = p.x, p.y, p.z
		c.n[3 * k], c.n[3 * k + 1], c.n[3 * k + 2] = n.x, n.y, n.z
	}
	stats: [8]f64
	if domain.guard_deform(c.deformer, c.v, c.n, c.out, &stats) != 0 {
		return
	}
	for i, k in c.vertex {
		view.positions[i] += [3]f32{c.out[3 * k], c.out[3 * k + 1], c.out[3 * k + 2]} / c.unit
	}
}
