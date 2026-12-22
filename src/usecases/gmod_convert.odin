package usecases

import "core:fmt"
import "core:strings"

import "../domain"

@(private)
gmod_convert_model :: proc(s: Services, source, directory, name: string, formats: domain.Rig_Export_Formats, engine_path: string, warnings: ^[dynamic]string = nil) -> (error: string) {
	if formats == {} {
		return "Choose at least one export format."
	}
	if formats - {.Fbx, .Glb, .Vmdl} != {} {
		return "Garry's Mod model conversion supports FBX, GLB, and VMDL formats only."
	}
	if strings.trim_space(source) == "" || s.files.kind(source) != .File {
		return fmt.aprintf("Cannot read %s.", source)
	}
	if strings.trim_space(directory) == "" || strings.trim_space(name) == "" {
		return "Choose an output folder and filename."
	}

	data, size, ok := s.files.read_from(source, 0, domain.RIG_MAXIMUM_IMPORT_BYTES, context.temp_allocator)
	if size > i64(domain.RIG_MAXIMUM_IMPORT_BYTES) {
		return "The Source model exceeds the 512 MB import limit."
	}
	if !ok || len(data) != int(size) {
		return fmt.aprintf("Cannot read %s.", source)
	}

	rotations: []quaternion128
	character: domain.Rig_Character
	character, error = mdl_character(s, source, data, false, &rotations)
	if error != "" {
		return error
	}

	rig: domain.Rig_Generated
	rig, error = gmod_build_source_rig(&character, rotations, .Vmdl in formats)
	if error != "" {
		return error
	}

	missing := make([dynamic]string, 0, 8, context.temp_allocator)
	request := domain.Rig_Export_Request {
		file_name = name,
		directory = directory,
		formats   = formats,
	}
	_, error = rig_export(
		s,
		&character,
		&rig,
		request,
		missing_textures = &missing,
		engine_path      = engine_path,
	)
	if error != "" {
		return error
	}

	if warnings != nil {
		seen := make(map[string]bool, len(character.import_warnings) + len(missing), context.temp_allocator)
		for w in character.import_warnings {
			trimmed := strings.trim_space(w)
			if trimmed == "" || trimmed in seen {
				continue
			}
			seen[trimmed] = true
			append(warnings, strings.clone(trimmed, warnings.allocator))
		}
		for m in missing {
			note := fmt.aprintf("Cannot find texture '%s'.", m)
			if note in seen {
				continue
			}
			seen[note] = true
			append(warnings, strings.clone(note, warnings.allocator))
		}
	}
	return ""
}

@(private = "file")
gmod_build_source_rig :: proc(character: ^domain.Rig_Character, rotations: []quaternion128, vmdl: bool) -> (rig: domain.Rig_Generated, error: string) {
	if len(character.existing_bones) == 0 || len(rotations) != len(character.existing_bones) || !character.has_existing_skin || len(character.existing_skin) != len(character.meshes) {
		return {}, "Expected a rigged Source model."
	}

	roots := 0
	for bone, i in character.existing_bones {
		if bone.parent < -1 || bone.parent >= i {
			return {}, "Invalid Source skeleton hierarchy."
		}
		if bone.parent < 0 {
			roots += 1
		}
	}
	if roots == 0 {
		return {}, "The Source model has no root bone."
	}

	need_synthetic_root := roots > 1
	bone_offset := need_synthetic_root ? 1 : 0
	total_bones := len(character.existing_bones) + bone_offset

	used_names := make(map[string]bool, total_bones * 2, context.temp_allocator)
	used_vmdl := make(map[string]bool, total_bones * 2, context.temp_allocator)

	synth_name := ""
	if need_synthetic_root {
		reserved_names := make(map[string]bool, len(character.existing_bones), context.temp_allocator)
		reserved_vmdl := make(map[string]bool, len(character.existing_bones), context.temp_allocator)
		for bone in character.existing_bones {
			trimmed := strings.trim_space(bone.name)
			if trimmed == "" {
				continue
			}
			reserved_names[strings.to_lower(trimmed, context.temp_allocator)] = true
			if vmdl {
				reserved_vmdl[strings.to_lower(domain.rig_vmdl_bone_name(trimmed, context.temp_allocator), context.temp_allocator)] = true
			}
		}
		synth_name = gmod_unique_bone_name("armature_root", "armature_root", 0, vmdl, &reserved_names, &reserved_vmdl)
	}

	bones := make([]domain.Rig_Bone, total_bones)
	defs := make([]domain.Rig_Bone_Definition, total_bones)

	if need_synthetic_root {
		name := gmod_unique_bone_name(synth_name, "armature_root", 0, vmdl, &used_names, &used_vmdl)
		bones[0] = {
			role     = name,
			name     = name,
			parent   = -1,
			position = {},
			rotation = 1,
			deform   = false,
		}
		defs[0] = {
			role     = name,
			name     = name,
			parent   = "",
			required = true,
			deform   = false,
		}
	}

	for src, i in character.existing_bones {
		dst_index := i + bone_offset
		parent := src.parent < 0 ? (need_synthetic_root ? 0 : -1) : src.parent + bone_offset
		bone_name := gmod_unique_bone_name(src.name, "bone", i, vmdl, &used_names, &used_vmdl)
		bones[dst_index] = {
			role     = bone_name,
			name     = bone_name,
			parent   = parent,
			position = src.position,
			rotation = domain.rig_q_normalize(rotations[i]),
			deform   = true,
		}
		parent_role := parent < 0 ? "" : bones[parent].role
		defs[dst_index] = {
			role     = bone_name,
			name     = bone_name,
			parent   = parent_role,
			required = true,
			deform   = true,
		}
	}

	profile := new(domain.Rig_Profile)
	profile^ = {
		version            = 1,
		id                 = "gmod-source",
		name               = "Source MDL",
		maximum_influences = 4,
		bones              = defs,
	}

	rig = {
		profile  = profile,
		bones    = bones,
		weights  = make(domain.Rig_Weights, len(character.meshes)),
		authored = true,
		report   = {authored = true},
	}

	if message := domain.rig_export_validate_frames(&rig); message != "" {
		return {}, message
	}

	for rows, part in character.existing_skin {
		if len(rows) != len(character.meshes[part].vertices) {
			return {}, "Skinning vertex count mismatch."
		}
		backing := make([]domain.Rig_Influence, len(rows) * 4)
		rig.weights[part] = make([][]domain.Rig_Influence, len(rows))
		at := 0
		for row, v in rows {
			first := at
			local: [4]domain.Rig_Influence
			count := 0
			for weight, k in row.weights {
				if !domain.rig_finite_f(weight) || weight <= 0 {
					continue
				}
				joint := int(row.joints[k])
				if joint < 0 || joint >= len(character.existing_bones) {
					return {}, "Invalid skin weight bone index."
				}
				target := i32(joint + bone_offset)
				merged := false
				for j in 0 ..< count {
					if local[j].bone == target {
						local[j].weight += weight
						merged = true
						break
					}
				}
				if !merged && count < 4 {
					local[count] = {bone = target, weight = weight}
					count += 1
				}
			}
			sum: f64
			for j in 0 ..< count {
				sum += f64(local[j].weight)
			}
			if count == 0 || !domain.rig_finite_f(f32(sum)) || sum <= 0 {
				local[0] = {bone = i32(bone_offset), weight = 1}
				count = 1
			} else {
				inv := 1.0 / sum
				for j in 0 ..< count {
					local[j].weight = f32(f64(local[j].weight) * inv)
				}
				for j in 1 ..< count {
					item := local[j]
					pos := j
					for pos > 0 && local[pos - 1].weight < item.weight {
						local[pos] = local[pos - 1]
						pos -= 1
					}
					local[pos] = item
				}
			}
			for j in 0 ..< count {
				backing[at] = local[j]
				at += 1
			}
			rig.weights[part][v] = backing[first:at]
		}
	}

	return rig, ""
}

@(private = "file")
gmod_unique_bone_name :: proc(raw, fallback_prefix: string, index: int, vmdl: bool, used_names, used_vmdl: ^map[string]bool) -> string {
	base := strings.trim_space(raw)
	if base == "" {
		base = fmt.aprintf("%s_%d", fallback_prefix, index)
	}
	candidate := base
	for n := 2; ; n += 1 {
		lower := strings.to_lower(candidate, context.temp_allocator)
		vmdl_lower := vmdl ? strings.to_lower(domain.rig_vmdl_bone_name(candidate, context.temp_allocator), context.temp_allocator) : ""
		if !(lower in used_names^) && (!vmdl || !(vmdl_lower in used_vmdl^)) {
			used_names^[lower] = true
			if vmdl {
				used_vmdl^[vmdl_lower] = true
			}
			return strings.clone(candidate)
		}
		candidate = fmt.aprintf("%s_%d", base, n)
	}
}
