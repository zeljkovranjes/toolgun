package usecases

import "core:path/filepath"
import "core:strings"

import ac "../domain/assetcheck"
import "../formats/hlsl"
import "../formats/kv3"
import "../keyvalues"

// A material group maps source slots (or the default group's VMAT paths)
// to actual materials. Its 'from' entries are not material dependencies.
@(private)
contract_group :: proc(scan: ^Contract_Scan, file: string, group: kv3.Value, defaults: bool) {
	if defaults && kv3.get_bool(group, "use_global_default") {
		scan.global = true
		contract_material(scan, file, kv3.get_string(group, "global_default_material"))
	}
	for remap in kv3.get_array(group, "remaps") {
		from := kv3.get_string(remap, "from")
		if defaults && from != "" {
			slot := strings.to_lower(base_name(from))
			if !strings.has_suffix(slot, ".vmat") {
				slot = strings.concatenate({slot, ".vmat"})
			}
			scan.remapped[slot] = true
		}
		contract_material(scan, file, kv3.get_string(remap, "to"))
	}
}

// Resolve unremapped slots the way the model preview does: the mesh's own
// directory, its materials subfolder, or a mounted materials directory.
@(private)
contract_slot :: proc(scan: ^Contract_Scan, mesh, slot: string) {
	if slot == "" {
		return
	}
	name := strings.to_lower(base_name(slot), context.temp_allocator)
	if !strings.has_suffix(name, ".vmat") {
		name = strings.concatenate({name, ".vmat"}, context.temp_allocator)
	}
	if scan.remapped[name] {
		return
	}
	near := join({filepath.dir(mesh), name}, context.temp_allocator)
	if scan.s.files.kind(near) == .File {
		contract_material(scan, mesh, strings.clone(near))
		return
	}
	local := join({filepath.dir(mesh), "materials", name}, context.temp_allocator)
	if scan.s.files.kind(local) == .File {
		contract_material(scan, mesh, strings.clone(local))
		return
	}
	contract_material(scan, mesh, strings.concatenate({"materials/", name}))
}

@(private)
contract_material :: proc(scan: ^Contract_Scan, owner, ref: string) {
	c := &scan.check
	file := ref
	if !filepath.is_abs(ref) {
		file = resolve(scan.s, scan.roots, ref)
	}
	key := file != "" ? file : ref
	if scan.materials[key] {
		return
	}
	scan.materials[key] = true
	if !strings.equal_fold(filepath.ext(ref), ".vmat") {
		if c.rules.materials {
			ac.contract_issue(c, .Contract_Material, owner, ref, "Expected a .vmat material, got '%s'", ref)
		}
		return
	}
	text, read := contract_text(scan, file)
	if !read {
		if c.rules.materials && resolve(scan.s, scan.roots, strings.concatenate({ref, "_c"}, context.temp_allocator)) == "" {
			ac.contract_issue(c, .Contract_Material, owner, ref, "Cannot read material '%s'", ref)
		}
		return
	}
	shader := ""
	// Visit fields in the parsed layer, not strings in comments, metadata or
	// inactive nested objects. Both VMAT encodings are in active use.
	if strings.has_prefix(strings.trim_left_space(text), "<!--") {
		root, why := kv3.parse(text)
		if why != "" {
			if c.rules.materials {
				ac.contract_issue(c, .Parse_Error, file, ref, "Invalid material: %s", why)
			}
			return
		}
		layer := kv3.get(root, "Layer0")
		if layer == nil {
			layer = root
		}
		fields, _ := layer.(kv3.Object)
		for m in fields {
			if value, ok := m.value.(string); ok {
				contract_material_field(scan, file, m.key, value, &shader)
			}
		}
	} else {
		root, ok := keyvalues.parse(text)
		if !ok {
			if c.rules.materials {
				ac.contract_issue(c, .Parse_Error, file, ref, "Invalid KeyValues material")
			}
			return
		}
		layer, found := keyvalues.find(root, "Layer0")
		if !found {
			layer = root
		}
		for m in layer.children {
			contract_material_field(scan, file, m.key, m.value, &shader)
		}
	}
	if shader == "" {
		if c.rules.materials {
			ac.contract_issue(c, .Missing_Shader, file, ref, "Material has no shader")
		}
		return
	}
	path, compiled := resolve(scan.s, scan.roots, shader), false
	for name in ac.shader_files(shader) {
		if path == "" {
			path = resolve(scan.s, scan.roots, name)
			compiled ||= path == "" && resolve(scan.s, scan.roots, strings.concatenate({name, "_c"}, context.temp_allocator)) != ""
		}
	}
	if path == "" {
		if c.rules.materials && !compiled {
			ac.contract_issue(c, .Missing_Shader, file, shader, "Cannot find shader '%s' in the model's content roots or engine", shader)
		}
		return
	}
	contract_shader(scan, path, 0)
}

@(private = "file")
contract_material_field :: proc(scan: ^Contract_Scan, file, key, value: string, shader: ^string) {
	if strings.equal_fold(key, "shader") {
		shader^ = strings.trim_space(value)
		return
	}
	if !scan.check.rules.materials || !strings.has_prefix(key, "Texture") || value == "" || strings.has_prefix(value, "[") {
		return
	}
	info, known := ac.extension_info(ac.extension_of(value))
	if !known || (info.type != .Image && info.type != .Texture) {
		return
	}
	if resolve(scan.s, scan.roots, value) == "" && resolve(scan.s, scan.roots, strings.concatenate({value, "_c"}, context.temp_allocator)) == "" {
		ac.contract_issue(&scan.check, .Contract_Material, file, value, "%s refers to missing texture '%s'", key, value)
	}
}

// Legacy VFX uses < Attribute("name"); > and Slang uses [Attribute("name")].
// Tokens omit comments and keep string literals intact. Includes are resolved
// beside their owner first and then against mounted shader and content roots.
@(private = "file")
contract_shader :: proc(scan: ^Contract_Scan, file: string, depth: int) {
	if scan.shaders[file] || depth > 32 || progress_cancelled(scan.progress) {
		return
	}
	scan.shaders[file] = true
	text, ok := contract_text(scan, file)
	if !ok || strings.trim_space(text) == "" {
		if scan.check.rules.materials && depth == 0 {
			ac.contract_issue(&scan.check, .Missing_Shader, file, "", "Shader is empty or unreadable")
		}
		return
	}
	if len(scan.check.rules.attributes) == 0 {
		return
	}
	unit := hlsl.parse(text, file, context.temp_allocator)
	tokens := unit.tokens
	for t, i in tokens {
		if t.text != "Attribute" || i == 0 || i + 3 >= len(tokens) || tokens[i + 1].text != "(" || tokens[i + 2].kind != .String || tokens[i + 3].text != ")" {
			continue
		}
		switch tokens[i - 1].text {
		case "<", ";", "[", ",":
			scan.check.attributes[strings.trim(tokens[i + 2].text, "\"")] = true
		}
	}
	for inc in unit.includes {
		name := strings.trim_prefix(inc.path, "./")
		included := join({filepath.dir(file), name})
		if scan.s.files.kind(included) != .File {
			included = resolve(scan.s, scan.roots, join({"shaders", name}, context.temp_allocator))
			if included == "" {
				included = resolve(scan.s, scan.roots, name)
			}
		}
		if included != "" {
			contract_shader(scan, included, depth + 1)
		}
	}
}
