package usecases

import "core:fmt"
import "core:slice"
import "core:strings"

import "../domain"
import "../formats/vmdl"

// Resolve creator names before writing anything, including for a dry run.
// materials is plan_materials' source-indexed bindings, not its DMX remaps:
// a replacement need not be used on any triangle of the default model.
export_parts :: proc(source: Retarget_Source, materials: []vmdl.Material_Remap, attachments, groups, skins: []string, allocator := context.allocator) -> (parts: vmdl.Export_Parts, error: string) {
	context.allocator = allocator
	if len(attachments) > 0 {
		parts.attachments = make([]vmdl.Attachment, len(attachments))
		bones := make([]string, len(source.skeleton.bones), context.temp_allocator)
		for b, i in source.skeleton.bones {
			bones[i] = vmdl.compiled_node_name(b.name, context.temp_allocator)
		}
		for spec, i in attachments {
			name, parent, problem := part_definition(spec, ':', "attachment", parts.attachments[:i])
			if problem != "" {
				return {}, problem
			}
			// Split only at the first colon: the bone can carry a namespace.
			bone := ""
			for b, j in source.skeleton.bones {
				if strings.equal_fold(parent, b.name) || strings.equal_fold(parent, bones[j]) {
					bone = bones[j]
					break
				}
			}
			if bone == "" {
				return {}, fmt.aprintf("attachment %s: no bone named %s", name, parent)
			}
			matches := 0
			for b in bones {
				if strings.equal_fold(b, bone) {
					matches += 1
				}
			}
			if matches > 1 {
				return {}, fmt.aprintf("attachment %s: multiple bones compile to %s", name, bone)
			}
			parts.attachments[i] = {name, strings.clone(bone)}
		}
	}
	if len(groups) > 0 {
		if problem := export_body_groups(&parts, source.meshes, groups); problem != "" {
			return {}, problem
		}
	}
	if len(skins) > 0 {
		if problem := export_material_groups(&parts, source, materials, skins); problem != "" {
			return {}, problem
		}
	}
	return
}

// Only change DMX node headers, not source meshes or the morph arrays shared
// by the controls of multiple parts. Most files already use safe names.
@(private)
export_part_meshes :: proc(meshes: []domain.Mesh, parts: vmdl.Export_Parts) -> []domain.Mesh {
	out := meshes
	copied := false
	for name, i in parts.meshes {
		if name != meshes[i].name {
			if !copied {
				out = slice.clone(meshes, context.temp_allocator)
				copied = true
			}
			out[i].name = name
		}
	}
	return out
}

@(private = "file")
part_pair :: proc(spec: string, separator: byte) -> (name, value: string) {
	if at := strings.index_byte(spec, separator); at >= 0 {
		return strings.trim_space(spec[:at]), strings.trim_space(spec[at + 1:])
	}
	return "", ""
}

@(private = "file")
part_definition :: proc(spec: string, separator: byte, kind: string, previous: []$T) -> (name, value, error: string) {
	name, value = part_pair(spec, separator)
	if name == "" || value == "" {
		return "", "", fmt.aprintf("invalid %s '%s': expected name%cvalue", kind, spec, separator)
	}
	if vmdl.compiled_node_name(name, context.temp_allocator) != name {
		return "", "", fmt.aprintf("invalid %s name '%s': use letters, digits and underscores", kind, name)
	}
	for p in previous {
		if strings.equal_fold(name, p.name) {
			return "", "", fmt.aprintf("duplicate %s name %s", kind, name)
		}
	}
	return
}

@(private = "file")
part_index :: proc(items: []$T, kind, name: string) -> (index: int, error: string) {
	index = -1
	for item, i in items {
		if strings.equal_fold(strings.trim_space(item.name), name) {
			if index >= 0 {
				return -1, fmt.aprintf("ambiguous %s name %s: rename one in the source", kind, name)
			}
			index = i
		}
	}
	if index < 0 {
		return -1, fmt.aprintf("no %s named %s", kind, name)
	}
	return
}

@(private = "file")
export_body_groups :: proc(parts: ^vmdl.Export_Parts, meshes: []domain.Mesh, groups: []string) -> string {
	// As in rig_export_vmdl, resolve collisions *after* making the names
	// ModelDoc-safe. Even unnamed and repeated base meshes need a filter.
	parts.meshes = make([]string, len(meshes))
	for mesh, i in meshes {
		name := vmdl.compiled_node_name(strings.trim_space(mesh.name), context.temp_allocator)
		parts.meshes[i], _ = domain.unique_name(name != "" ? name : "mesh", parts.meshes[:i])
	}
	parts.groups = make([]vmdl.Body_Group, len(groups))
	owners := make([]string, len(meshes), context.temp_allocator)
	choice_count := 0
	for spec, i in groups {
		name, list, problem := part_definition(spec, '=', "body group", parts.groups[:i])
		if problem != "" {
			return problem
		}
		values := strings.split(list, ",", context.temp_allocator)
		if len(values) < 2 {
			return fmt.aprintf("body group %s: give at least two choices (use '-' for off)", name)
		}
		choice_count += len(values)
		if choice_count > 64 {
			return "body groups exceed the 64 choices in s&box's body group mask"
		}
		choices := make([]string, len(values))
		off := false
		for value, j in values {
			mesh := strings.trim_space(value)
			if mesh == "" {
				return fmt.aprintf("body group %s: empty mesh name (use '-' for off)", name)
			}
			if mesh == "-" {
				if off {
					return fmt.aprintf("body group %s: duplicate off choice", name)
				}
				off = true
				continue
			}
			index, issue := part_index(meshes, "mesh", mesh)
			if issue != "" {
				return fmt.aprintf("body group %s: %s", name, issue)
			}
			if owners[index] != "" {
				return fmt.aprintf("body group %s: mesh %s already used in %s", name, mesh, owners[index])
			}
			owners[index] = name
			choices[j] = parts.meshes[index]
		}
		if off {
			for choice in choices {
				if strings.equal_fold(choice, "off") {
					return fmt.aprintf("body group %s: mesh %s conflicts with the off choice", name, choice)
				}
			}
		}
		parts.groups[i] = {name, choices}
	}
	return ""
}

// An authored material stays in its project. Resolve it against the output
// model's mounts before planning generated VMATs or shared textures.
@(private)
export_material_paths :: proc(s: Services, source: Retarget_Source, specs: []string, out, root, engine: string) -> (paths: []string, error: string) {
	if len(specs) == 0 {
		return
	}
	paths = make([]string, len(source.materials), context.temp_allocator)
	roots := make([dynamic]string, context.temp_allocator)
	append(&roots, root)
	if proj, _, found := find_project(s, root, context.temp_allocator); found {
		if project, _, ok := load_project(s, proj, context.temp_allocator); ok {
			for mount in asset_check_roots(s, project, domain.project_settings(project, context.temp_allocator), engine) {
				if mount.folder != root {
					append(&roots, mount.folder)
				}
			}
		}
	}
	for spec in specs {
		name, path := part_pair(spec, '=')
		path = forward(path)
		if name == "" || !strings.has_suffix(strings.to_lower(path, context.temp_allocator), ".vmat") || strings.has_prefix(path, "/") || strings.contains_any(path, ":\"\n\r") || strings.contains(path, "../") {
			return nil, fmt.aprintf("expected a material name and asset path, e.g. Coat=materials/coat.vmat, got '%s'", spec)
		}
		index, problem := part_index(source.materials, "material", name)
		if problem != "" {
			return nil, problem
		}
		if paths[index] != "" {
			return nil, fmt.aprintf("a material was already assigned to %s", name)
		}
		if resolve(s, roots[:], path) == "" && resolve(s, roots[:], fmt.tprintf("%s_c", path)) == "" {
			return nil, fmt.aprintf("%s: material %s not found in %s's asset roots", name, path, out)
		}
		paths[index] = path
	}
	return
}

@(private = "file")
export_material_groups :: proc(parts: ^vmdl.Export_Parts, source: Retarget_Source, materials: []vmdl.Material_Remap, skins: []string) -> string {
	used := make([]bool, len(materials), context.temp_allocator)
	for mesh in source.meshes {
		for part in mesh.parts {
			if part.material >= 0 && part.material < len(used) {
				used[part.material] = true
			}
		}
	}
	parts.skins = make([]vmdl.Material_Group, len(skins))
	for spec, i in skins {
		name, list, problem := part_definition(spec, '=', "material group", parts.skins[:i])
		if problem != "" {
			return problem
		}
		if strings.equal_fold(name, "default") {
			return "material group 'default' is reserved for the model's base materials"
		}
		values := strings.split(list, ",", context.temp_allocator)
		remaps := make([]vmdl.Material_Remap, len(values))
		for value, j in values {
			from, to := part_pair(value, ':')
			if from == "" || to == "" {
				return fmt.aprintf("material group %s: expected source:replacement, got '%s'", name, value)
			}
			base, base_error := part_index(source.materials, "material", from)
			if base_error != "" {
				return fmt.aprintf("material group %s: %s", name, base_error)
			}
			replacement, replacement_error := part_index(source.materials, "material", to)
			if replacement_error != "" {
				return fmt.aprintf("material group %s: %s", name, replacement_error)
			}
			if !used[base] {
				return fmt.aprintf("material group %s: no mesh uses %s", name, from)
			}
			r := vmdl.Material_Remap{materials[base].to, materials[replacement].to}
			if strings.equal_fold(r.from, r.to) {
				return fmt.aprintf("material group %s: %s and %s are the same material", name, from, to)
			}
			for prior in remaps[:j] {
				if strings.equal_fold(prior.from, r.from) {
					return fmt.aprintf("material group %s: repeated source material %s", name, from)
				}
			}
			remaps[j] = r
		}
		parts.skins[i] = {name, remaps}
	}
	return ""
}
