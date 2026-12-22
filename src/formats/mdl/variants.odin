package mdl

import "core:fmt"

import "../model"

// read_meshes emits one mesh per non-blank studio model, in file order.
// Keep blank choices in the switch, without manufacturing empty geometry.
read_variants :: proc(data: []byte, meshes, materials: int) -> (out: model.Source_Variants, error: string) {
	if len(data) < 240 {return {}, "MDL: incomplete body part table"}
	bodies, nb := table(data, 0, 232, 16)
	if nb < 1 || nb > 4096 {return {}, "MDL: invalid body part count"}
	groups := make([dynamic]model.Source_Body_Group)
	mesh, remaining := 0, 4096
	for b in 0 ..< nb {
		body := bodies + b*16
		first, count := table(data, body, 4, 148, 8)
		if count < 0 || count > remaining {return {}, "MDL: invalid body group choices"}
		remaining -= count
		group: model.Source_Body_Group
		if count > 1 {
			if offset := int(i32_at(data, body)); offset > 0 {group.name, _ = path_at(data, body + offset)}
			if group.name == "" {group.name = fmt.aprintf("body_%d", b)}
			group.choices = make([]int, count)
		}
		for i in 0 ..< count {
			at := first + i*148
			blank := i32_at(data, at + 80) == 0 && i32_at(data, at + 72) == 0
			if count > 1 {group.choices[i] = blank ? -1 : mesh}
			if !blank {mesh += 1}
		}
		if count > 1 {append(&groups, group)}
	}
	if mesh != meshes {return {}, "MDL: body group mesh count mismatch"}
	out.groups = groups[:]
	refs, families, start := int(i32_at(data, 220)), int(i32_at(data, 224)), int(i32_at(data, 228))
	if families <= 1 {return}
	if refs < 1 || refs > materials || families > 4096 || start <= 0 || refs*families > 1_000_000 || start + refs*families*2 > len(data) {
		return {}, "MDL: invalid skin families"
	}
	out.skins = make([][]int, families)
	for &skin, i in out.skins {
		skin = make([]int, refs)
		for &id, j in skin {
			id = u16_at(data, start + 2*(i*refs+j))
			if id >= materials {return {}, "MDL: invalid skin family material"}
		}
	}
	return
}
