package mdl

import "base:intrinsics"
import "core:math"
import "core:slice"

@(private = "file")
VTX_HEADER_SIZE :: 36
@(private = "file")
VTX_GROUP_LEGACY :: 25
@(private = "file")
VTX_GROUP_EXTENDED :: 33
@(private = "file")
VTX_STRIP_LEGACY :: 27
@(private = "file")
VTX_STRIP_EXTENDED :: 35

@(private = "file")
VTX_Status :: enum {
	Valid,
	Corrupt,
	Topology,
	Subdivision,
}

@(private = "file")
VTX_Range :: struct {
	start, end: int,
}

@(private = "file")
VTX_Batch :: struct {
	at, count: int,
}

@(private = "file")
VTX_Plan :: struct {
	status:   VTX_Status,
	error:    string,
	progress: int,
	groups:   [dynamic]VTX_Batch,
	strips:   [dynamic]VTX_Batch,
}

// Convert Garry's Mod / Source 2013 extended VTX layouts (33-byte strip groups,
// 35-byte strips) into legacy v7 (25/27) in a same-length owned copy. Returns
// nil, "" when the input is already valid legacy (or ambiguous legacy-compatible).
gmod_vtx :: proc(data: []byte) -> (converted: []byte, error: string) {
	leg := validate_vtx(data, false)
	defer destroy_plan(&leg)

	if leg.status == .Subdivision {
		return nil, leg.error
	}

	ext := validate_vtx(data, true)
	defer destroy_plan(&ext)

	if ext.status == .Topology || ext.status == .Subdivision {
		return nil, ext.error
	}
	if leg.status == .Valid {
		return nil, ""
	}
	if ext.status != .Valid {
		if ext.progress > leg.progress {
			return nil, ext.error
		}
		return nil, leg.error
	}

	converted = slice.clone(data)
	for batch in ext.groups {
		for g in 0 ..< batch.count {
			old_at := batch.at + g * VTX_GROUP_EXTENDED
			new_at := batch.at + g * VTX_GROUP_LEGACY
			copy(converted[new_at:new_at + VTX_GROUP_LEGACY], data[old_at:old_at + VTX_GROUP_LEGACY])
			for field in ([3]int{4, 12, 20}) {
				old_off := int(i32_at(data, old_at + field))
				if old_off != 0 {
					put_i32(converted, new_at + field, (old_at + old_off) - new_at)
				}
			}
		}
		slack_start := batch.at + batch.count * VTX_GROUP_LEGACY
		slack_end := batch.at + batch.count * VTX_GROUP_EXTENDED
		slice.zero(converted[slack_start:slack_end])
	}
	for batch in ext.strips {
		for s in 0 ..< batch.count {
			old_at := batch.at + s * VTX_STRIP_EXTENDED
			new_at := batch.at + s * VTX_STRIP_LEGACY
			copy(converted[new_at:new_at + VTX_STRIP_LEGACY], data[old_at:old_at + VTX_STRIP_LEGACY])
			if converted[new_at + 18] == 0 {
				converted[new_at + 18] = 1
			}
			n_bsc := int(i32_at(data, old_at + 19))
			old_bsc_off := int(i32_at(data, old_at + 23))
			if n_bsc > 0 || old_bsc_off != 0 {
				put_i32(converted, new_at + 23, (old_at + old_bsc_off) - new_at)
			}
		}
		slack_start := batch.at + batch.count * VTX_STRIP_LEGACY
		slack_end := batch.at + batch.count * VTX_STRIP_EXTENDED
		slice.zero(converted[slack_start:slack_end])
	}
	return converted, ""
}

@(private = "file")
destroy_plan :: proc(plan: ^VTX_Plan) {
	delete(plan.groups)
	delete(plan.strips)
}

@(private = "file")
validate_vtx :: proc(data: []byte, extended: bool) -> (plan: VTX_Plan) {
	if len(data) < VTX_HEADER_SIZE || i32_at(data, 0) != 7 {
		plan.status = .Corrupt
		plan.error = "VTX: expected Source optimized model version 7"
		return
	}
	lods := int(i32_at(data, 20))
	if lods < 1 || lods > 8 {
		plan.status = .Corrupt
		plan.error = "VTX: invalid detail level count"
		return
	}

	ranges := make([dynamic]VTX_Range, 0, 64)
	defer delete(ranges)
	used := VTX_HEADER_SIZE
	append(&ranges, VTX_Range{0, VTX_HEADER_SIZE})

	add_range :: proc(ranges: ^[dynamic]VTX_Range, used: ^int, start, size, limit: int) -> bool {
		if size == 0 {
			return true
		}
		if start < 0 || size < 0 || start + size > limit || used^ + size > limit {
			return false
		}
		used^ += size
		append(ranges, VTX_Range{start, start + size})
		return true
	}

	mat_rep := int(i32_at(data, 24))
	if mat_rep < 0 {
		plan.status = .Corrupt
		plan.error = "VTX: invalid material replacement list offset"
		return
	}
	if mat_rep > 0 {
		if !add_range(&ranges, &used, mat_rep, lods * 8, len(data)) {
			plan.status = .Corrupt
			plan.error = "VTX: invalid or overlapping material replacement list"
			return
		}
		for l in 0 ..< lods {
			rep_at, n_rep := table(data, mat_rep + 8*l, 0, 6)
			if n_rep < 0 {
				plan.status = .Corrupt
				plan.error = "VTX: invalid material replacement table"
				return
			}
			if !add_range(&ranges, &used, rep_at, n_rep * 6, len(data)) {
				plan.status = .Corrupt
				plan.error = "VTX: invalid or overlapping material replacements"
				return
			}
		}
	}

	bodies, nb := table(data, 0, 28, 8)
	if nb <= 0 || nb > 4096 || !add_range(&ranges, &used, bodies, nb * 8, len(data)) {
		plan.status = .Corrupt
		plan.error = "VTX: invalid body part table"
		return
	}

	group_stride := extended ? VTX_GROUP_EXTENDED : VTX_GROUP_LEGACY
	strip_stride := extended ? VTX_STRIP_EXTENDED : VTX_STRIP_LEGACY
	has_topology := false
	has_subdivision := false
	subdiv_error := ""

	for b in 0 ..< nb {
		models, nm := table(data, bodies + 8*b, 0, 8)
		if nm < 0 || nm > 4096 || !add_range(&ranges, &used, models, nm * 8, len(data)) {
			plan.status = .Corrupt
			plan.error = "VTX: invalid body part model table"
			return
		}
		for m in 0 ..< nm {
			lods_at, levels := table(data, models + 8*m, 0, 12)
			if levels != lods || !add_range(&ranges, &used, lods_at, levels * 12, len(data)) {
				plan.status = .Corrupt
				plan.error = "VTX: invalid model detail levels"
				return
			}
			for l in 0 ..< levels {
				lod := lods_at + 12*l
				sp := f32_at(data, lod + 8)
				if math.is_nan(sp) || math.is_inf(sp) {
					plan.status = .Corrupt
					plan.error = "VTX: invalid LOD switch point"
					return
				}
				meshes_at, nmeshes := table(data, lod, 0, 9)
				if nmeshes < 0 || nmeshes > 65536 || !add_range(&ranges, &used, meshes_at, nmeshes * 9, len(data)) {
					plan.status = .Corrupt
					plan.error = "VTX: invalid LOD mesh table"
					return
				}
				for mi in 0 ..< nmeshes {
					groups_at, ng := table(data, meshes_at + 9*mi, 0, group_stride)
					if ng < 0 || ng > 65536 || !add_range(&ranges, &used, groups_at, ng * group_stride, len(data)) {
						plan.status = .Corrupt
						plan.error = "VTX: invalid strip group table"
						return
					}
					if extended && ng > 0 {
						append(&plan.groups, VTX_Batch{at = groups_at, count = ng})
					}
					for g in 0 ..< ng {
						group_at := groups_at + g * group_stride
						verts_at, nv := table(data, group_at, 0, 9)
						ids_at, ni := table(data, group_at, 8, 2)
						strips_at, ns := table(data, group_at, 16, strip_stride)
						if nv <= 0 || nv > 65536 || ni < 3 || ns <= 0 || ns > ni {
							plan.status = .Corrupt
							plan.error = "VTX: invalid strip group vertex, index or strip table"
							return
						}
						if !add_range(&ranges, &used, verts_at, nv * 9, len(data)) ||
						   !add_range(&ranges, &used, ids_at, ni * 2, len(data)) ||
						   !add_range(&ranges, &used, strips_at, ns * strip_stride, len(data)) {
							plan.status = .Corrupt
							plan.error = "VTX: overlapping or out-of-bounds strip group tables"
							return
						}
						for k in 0 ..< ni {
							if u16_at(data, ids_at + 2*k) >= nv {
								plan.status = .Corrupt
								plan.error = "VTX: strip group vertex index out of bounds"
								return
							}
						}
						if extended {
							num_topo := int(i32_at(data, group_at + 25))
							topo_off := int(i32_at(data, group_at + 29))
							if num_topo < 0 {
								plan.status = .Corrupt
								plan.error = "VTX: invalid strip group topology count"
								return
							}
							if topo_off < 0 || group_at + topo_off > len(data) {
								plan.status = .Corrupt
								plan.error = "VTX: invalid strip group topology offset"
								return
							}
							if num_topo > 0 {
								has_topology = true
							}
							append(&plan.strips, VTX_Batch{at = strips_at, count = ns})
						}
						plan.progress += 1

						for s in 0 ..< ns {
							strip_at := strips_at + s * strip_stride
							s_ni := int(i32_at(data, strip_at))
							s_ioff := int(i32_at(data, strip_at + 4))
							s_nv := int(i32_at(data, strip_at + 8))
							s_voff := int(i32_at(data, strip_at + 12))
							num_bones := int(i16_at(data, strip_at + 16))
							flags := data[strip_at + 18]
							if s_ni < 3 || s_ioff < 0 || s_ioff + s_ni > ni {
								plan.status = .Corrupt
								plan.error = "VTX: strip index range out of bounds"
								return
							}
							if s_nv <= 0 || s_voff < 0 || s_voff + s_nv > nv {
								plan.status = .Corrupt
								plan.error = "VTX: strip vertex range out of bounds"
								return
							}
							if num_bones < 0 {
								plan.status = .Corrupt
								plan.error = "VTX: invalid strip bone count"
								return
							}
							if (flags & 0x0C) != 0 {
								has_subdivision = true
								subdiv_error = "VTX: subdivision quad strips are not supported"
							} else if flags != 0 && flags != 1 && flags != 2 {
								has_subdivision = true
								subdiv_error = "VTX: unsupported strip topology flags"
							} else if flags != 2 && s_ni % 3 != 0 {
								plan.status = .Corrupt
								plan.error = "VTX: triangle list strip has incomplete triangle"
								return
							}

							bsc_at, n_bsc := table(data, strip_at, 19, 8)
							if n_bsc < 0 || !add_range(&ranges, &used, bsc_at, n_bsc * 8, len(data)) {
								plan.status = .Corrupt
								plan.error = "VTX: invalid strip bone state change table"
								return
							}
							if extended {
								num_topo := int(i32_at(data, strip_at + 27))
								topo_off := int(i32_at(data, strip_at + 31))
								if num_topo < 0 {
									plan.status = .Corrupt
									plan.error = "VTX: invalid strip topology count"
									return
								}
								if topo_off < 0 || strip_at + topo_off > len(data) {
									plan.status = .Corrupt
									plan.error = "VTX: invalid strip topology offset"
									return
								}
								if num_topo > 0 {
									has_topology = true
								}
							}
							plan.progress += 1
						}
					}
				}
			}
		}
	}

	slice.sort_by(ranges[:], proc(a, b: VTX_Range) -> bool {
		if a.start != b.start {
			return a.start < b.start
		}
		return a.end < b.end
	})
	for i in 1 ..< len(ranges) {
		if ranges[i].start < ranges[i - 1].end {
			plan.status = .Corrupt
			plan.error = "VTX: overlapping or aliased tables"
			return
		}
	}

	if has_topology {
		plan.status = .Topology
		plan.error = "VTX: subdivision topology indices are not supported"
		return
	}
	if has_subdivision {
		plan.status = .Subdivision
		plan.error = subdiv_error
		return
	}
	plan.status = .Valid
	return
}

@(private = "file")
i16_at :: #force_inline proc(data: []byte, at: int) -> i16 {
	return i16(intrinsics.unaligned_load((^i16le)(&data[at])))
}

@(private = "file")
put_i32 :: #force_inline proc(data: []byte, at: int, value: int) {
	intrinsics.unaligned_store((^i32le)(&data[at]), i32le(value))
}
