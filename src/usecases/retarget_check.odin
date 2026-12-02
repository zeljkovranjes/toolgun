package usecases

import "../domain"

// A model's texture and deformity check: what retarget_open reads, and each
// mesh part with its material, textures and rest-against-bind bounds.
Retarget_Check :: struct {
	source: Retarget_Source,
	parts:  []domain.Part_Check,
	passed: bool,
}

retarget_check :: proc(s: Services, path: string, allocator := context.allocator, engine_path := "") -> (check: Retarget_Check, error: string) {
	context.allocator = allocator
	check.source, error = retarget_open(s, path, allocator, engine_path)
	if error != "" {
		return
	}
	source := &check.source
	check.parts = domain.check_parts(source.meshes, source.materials, source.material_reports, len(source.skeleton.bones))
	check.passed = true
	for p in check.parts {
		check.passed &&= !domain.part_failed(p)
	}
	return
}
