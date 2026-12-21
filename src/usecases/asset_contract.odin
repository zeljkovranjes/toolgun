package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import "../domain"
import ac "../domain/assetcheck"
import "../formats/kv3"
import "../formats/model"
import "../formats/vmdl"

// A focused source check. Do not index, compile, cache or offer repairs for
// the rest of the project. Generated models outside a project work too.
@(private)
Contract_Scan :: struct {
	s:        Services,
	report:   ^Asset_Check_Report,
	progress: ^Progress,
	roots:    []string,
	check:    ac.Contract_Review,
	graph:    string,
	scale:    f64,
	nodes:    [dynamic]Contract_Node,
	prefabs:  map[string]bool,
	materials: map[string]bool,
	shaders:  map[string]bool,
	remapped: map[string]bool,
	global:   bool,
}

@(private)
Contract_Node :: struct {
	file, class: string,
	value:       kv3.Value,
}

@(private)
asset_contract_check :: proc(s: Services, request: Asset_Check_Request, report: ^Asset_Check_Report, progress: ^Progress) -> string {
	if !strings.equal_fold(filepath.ext(request.path), ".vmdl") {
		return "check --contract needs a .vmdl model path"
	}
	report.model = s.files.absolute_path(request.path, context.allocator)
	report.contract = s.files.absolute_path(request.contract, context.allocator)
	report.title = filepath.base(report.model)
	report.project_dir = filepath.dir(report.model)
	scan := Contract_Scan{s = s, report = report, progress = progress, scale = 1}
	text, ok := contract_text(&scan, report.contract)
	if !ok {
		return fmt.aprintf("cannot read contract %s", report.contract)
	}
	rules, why := ac.parse_contract(text)
	if why != "" {
		return fmt.aprintf("%s: %s", report.contract, why)
	}
	c := &scan.check
	c.model, c.rules = report.model, rules
	roots := make([dynamic]string)
	// Use the same library and cloud mounts as the publisher. A loose
	// model can also resolve paths relative to its containing folders.
	if proj, _, found := find_project(s, report.project_dir, context.temp_allocator); found {
		if project, _, loaded := load_project(s, proj, context.temp_allocator); loaded {
			for mount in asset_check_roots(s, project, domain.project_settings(project, context.temp_allocator), request.engine) {
				append(&roots, mount.folder)
			}
		}
	}
	if len(roots) == 0 && request.engine != "" {
		append(&roots, join({request.engine, "core"}))
	}
	append(&roots, ..content_roots(s, report.model, request.engine))
	scan.roots = roots[:]
	if err := contract_document(&scan, report.model, 0); err != "" {
		return err
	}
	if len(rules.parameters) > 0 {
		switch {
		case scan.graph == "":
			ac.contract_graph(c, "", "")
		case !strings.equal_fold(filepath.ext(scan.graph), ".ag"):
			ac.contract_issue(c, .Contract_Parameter, c.model, scan.graph, "Expected an exposed .ag graph, got '%s'", scan.graph)
		case:
			file := resolve(s, scan.roots, scan.graph)
			if graph, found := contract_text(&scan, file); found {
				ac.contract_graph(c, file, graph)
			} else {
				ac.contract_issue(c, .Missing_Reference, c.model, scan.graph, "Cannot read animation graph '%s'", scan.graph)
			}
		}
	}
	contract_sources(&scan)
	if progress_cancelled(progress) {
		return "Cancelled"
	}
	if rules.materials && len(scan.materials) == 0 {
		ac.contract_issue(c, .Contract_Material, c.model, "", "No model materials were assigned")
	}
	ac.contract_finish(c)
	report.findings, report.notes = c.findings[:], c.notes
	return ""
}

@(private)
contract_text :: proc(scan: ^Contract_Scan, file: string) -> (text: string, ok: bool) {
	if file == "" || progress_cancelled(scan.progress) {
		return "", false
	}
	bytes, read := scan.s.files.read_file(file, context.allocator)
	if read {
		contract_count(scan, i64(len(bytes)))
	}
	return string(bytes), read
}

@(private = "file")
contract_count :: proc(scan: ^Contract_Scan, bytes: i64) {
	scan.report.files += 1
	scan.report.read += 1
	scan.report.bytes += bytes
	progress_step(scan.progress)
}

@(private = "file")
contract_document :: proc(scan: ^Contract_Scan, file: string, depth: int) -> string {
	if depth > 16 || scan.prefabs[file] {
		return fmt.aprintf("cyclic or too deeply nested ModelDoc prefab: %s", file)
	}
	text, read := contract_text(scan, file)
	if !read {
		return fmt.aprintf("cannot read model document %s", file)
	}
	root, why := kv3.parse(text)
	if why != "" {
		return fmt.aprintf("%s: %s", file, why)
	}
	node := kv3.get(root, "rootNode")
	if kv3.get_string(node, "_class") != "RootNode" {
		return fmt.aprintf("%s: expected a ModelDoc RootNode", file)
	}
	if depth == 0 {
		scan.graph = kv3.get_string(node, "animation_graph_name")
		rules := &scan.check.rules
		// Only the root document chooses the graph. A parameters-only
		// contract does not require unrelated prefabs, meshes or materials.
		if !rules.bounds && !rules.collision && !rules.materials && !rules.obsolete_nodes && len(rules.attachments) == 0 && len(rules.attributes) == 0 {
			return ""
		}
	}
	scan.prefabs[file] = true
	contract_visit(scan, file, node, depth)
	delete_key(&scan.prefabs, file)
	return ""
}

@(private = "file")
contract_visit :: proc(scan: ^Contract_Scan, file: string, node: kv3.Value, depth: int) {
	if kv3.get_bool(node, "disabled") || progress_cancelled(scan.progress) {
		return
	}
	c := &scan.check
	class := kv3.get_string(node, "_class")
	switch class {
	case "Prefab":
		ref := kv3.get_string(node, "target_file")
		path := resolve(scan.s, scan.roots, ref)
		if path == "" {
			ac.contract_issue(c, .Missing_Reference, file, ref, "Cannot find ModelDoc prefab '%s'", ref)
		} else if why := contract_document(scan, path, depth + 1); why != "" {
			ac.contract_issue(c, .Parse_Error, file, ref, "%s", why)
		}
		return
	case "JiggleBoneList", "JiggleBone", "Softbody", "SoftbodyList":
		if c.rules.obsolete_nodes {
			ac.contract_issue(c, .Obsolete_Node, file, class, "ModelDoc no longer compiles %s; replace it with physics bodies and joints", class)
		}
		return
	case "Bone":
		if name := kv3.get_string(node, "name"); name != "" {
			c.bones[strings.to_lower(name)] = true
		}
	case "Attachment":
		ac.contract_attachment(c, file, node)
	case "ModelModifier_ScaleAndMirror":
		scan.scale *= kv3.get_number(node, "scale", 1)
	case "PhysicsHullFromRender", "PhysicsMeshFromRender":
		if c.rules.collision {
			c.from_render, c.collision = true, true
		}
	case "DefaultMaterialGroup", "MaterialGroup":
		if c.rules.materials || len(c.rules.attributes) > 0 {
			contract_group(scan, file, node, class == "DefaultMaterialGroup")
		}
	case "SkeletonFile", "RenderMeshFile", "PhysicsHullFile", "PhysicsMeshFile", "RenameBone", "RenderPrimitiveBox", "RenderPrimitivePlane", "RenderPrimitiveSphere":
		// Model scale, material remaps and attachment requirements need not
		// come before the render nodes they affect.
		append(&scan.nodes, Contract_Node{file, class, node})
	case:
		if strings.has_prefix(class, "PhysicsShape") {
			ac.contract_shape(c, file, class, node)
		}
	}
	for child in kv3.get_array(node, "children") {
		contract_visit(scan, file, child, depth)
	}
}

@(private = "file")
contract_sources :: proc(scan: ^Contract_Scan) {
	c := &scan.check
	materials := c.rules.materials || len(c.rules.attributes) > 0
	geometry := c.rules.bounds || c.from_render
	need_bones := len(c.attachments) > 0
	scenes := make(map[string]model.Scene, context.temp_allocator)
	for n in scan.nodes {
		if progress_cancelled(scan.progress) {
			return
		}
		node := n.value
		if strings.has_prefix(n.class, "RenderPrimitive") {
			ac.contract_shape(c, n.file, n.class, node)
			if materials && !scan.global {
				contract_material(scan, n.file, kv3.get_string(node, "material_name"))
			}
			continue
		}
		render := n.class == "RenderMeshFile"
		collision := n.class == "PhysicsHullFile" || n.class == "PhysicsMeshFile"
		if n.class == "RenameBone" || collision && !c.rules.collision || n.class == "SkeletonFile" && !need_bones {
			continue
		}
		if render && !geometry && !need_bones && (!materials || scan.global) {
			continue
		}
		if collision {
			c.collision = true
		}
		ref := kv3.get_string(node, "filename")
		// A missing mesh is not itself a shader attribute violation. If
		// only looking for attributes, report just the required keys absent.
		need_source := geometry || collision || need_bones || c.rules.materials
		file := resolve(scan.s, scan.roots, ref)
		if file == "" {
			if need_source {
				ac.contract_issue(c, .Missing_Reference, n.file, ref, "Cannot find %s source '%s'", n.class, ref)
			}
			continue
		}
		scene, cached := scenes[file]
		if !cached {
			error: string
			scene, error = read_mesh_file(scan.s, file)
			if entry, ok := scan.s.files.stat(file, context.temp_allocator); ok {
				contract_count(scan, entry.size)
			}
			if error != "" {
				if need_source {
					ac.contract_issue(c, .Parse_Error, file, ref, "Cannot read %s: %s", n.class, error)
				}
				continue
			}
			scenes[file] = scene
		}
		if !collision && need_bones {
			for bone in scene.skeleton.bones {
				c.bones[strings.to_lower(bone.name)] = true
			}
		}
		if !render && !collision {
			continue
		}
		filter := kv3.get(node, "import_filter")
		exceptions := make([dynamic]string, context.temp_allocator)
		for item in kv3.get_array(filter, "exception_list") {
			if value, ok := item.(string); ok {
				append(&exceptions, value)
			}
		}
		selection := vmdl.Render_Mesh{exclude_by_default = kv3.get_bool(filter, "exclude_by_default"), exceptions = exceptions[:]}
		matched := false
		for mesh in scene.meshes {
			if !keeps(selection, mesh.name) {
				continue
			}
			matched = true
			c.render ||= render
			if collision || geometry {
				ac.contract_mesh(c, file, mesh, scan.scale * kv3.get_number(node, "import_scale", 1), collision)
			}
			if render && materials && !scan.global {
				for part in mesh.parts {
					if part.material >= 0 && part.material < len(scene.materials) {
						contract_slot(scan, file, scene.materials[part.material].name)
					}
				}
			}
		}
		if !matched && (collision || geometry) {
			kind := collision || !c.rules.bounds ? ac.Kind.Contract_Collision : ac.Kind.Contract_Bounds
			ac.contract_issue(c, kind, n.file, ref, "%s selects no geometry in '%s'", n.class, ref)
		}
	}
	if (c.rules.bounds || c.rules.collision) && !(scan.scale > 0 && scan.scale <= f64(max(f32))) {
		kind := c.rules.bounds ? ac.Kind.Contract_Bounds : ac.Kind.Contract_Collision
		ac.contract_issue(c, kind, c.model, "scale", "Model scale must be finite and positive")
	}
	if need_bones {
		for n in scan.nodes {
			if n.class == "RenameBone" {
				old := strings.to_lower(kv3.get_string(n.value, "original_bone_name"), context.temp_allocator)
				if c.bones[old] {
					delete_key(&c.bones, old)
					c.bones[strings.to_lower(kv3.get_string(n.value, "new_bone_name"))] = true
				}
			}
		}
	}
}
