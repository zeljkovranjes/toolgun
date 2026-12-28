package assetcheck

import "base:runtime"
import "core:strings"

import "../../formats/kv3"
import "../../formats/vmdl"

// What a parsed .vmdl or .vmdl_prefab holds. A list that is there can be
// empty, so its items are counted.
read_model_source :: proc(root: kv3.Value, allocator: runtime.Allocator) -> (source: Model_Source) {
	r := Source_Reader {
		source    = &source,
		prefabs   = make([dynamic]string, allocator),
		pieces    = make([dynamic]string, allocator),
		allocator = allocator,
	}
	read_source_node(&r, kv3.get(root, "rootNode"), false)
	source.prefabs, source.pieces = r.prefabs[:], r.pieces[:]
	return
}

@(private = "file")
Source_Reader :: struct {
	source:    ^Model_Source,
	prefabs:   [dynamic]string,
	pieces:    [dynamic]string,
	allocator: runtime.Allocator,
}

@(private = "file")
read_source_node :: proc(r: ^Source_Reader, node: kv3.Value, loose: bool) {
	// ModelDoc compiles nothing of a disabled node.
	if node == nil || kv3.get_bool(node, "disabled") {
		return
	}
	s := r.source
	loose := loose
	class := kv3.get_string(node, "_class")
	switch class {
	case "Folder":
		loose ||= vmdl.sway_is_folder(node)
	case "Prefab":
		if path := kv3.get_string(node, "target_file"); path != "" {
			append(&r.prefabs, strings.clone(path, r.allocator))
		}
	case "PhysicsShapeCapsule", "PhysicsShapeCylinder", "PhysicsShapeSphere", "PhysicsShapeBox", "PhysicsShapeHull", "PhysicsHullFile", "PhysicsMeshFile", "PhysicsHullFromRender", "PhysicsMeshFromRender":
		if loose {
			s.loose_bones += 1
		} else {
			s.shapes += 1
		}
	case "PhysicsJointConical", "PhysicsJointRevolute", "PhysicsJointSpherical":
		s.joints += loose ? 0 : 1
	case "HitboxCapsule":
		s.hitboxes += 1
	case "LODGroup":
		s.lods += 1
	case "JiggleBone", "Softbody":
		s.jiggle += 1
	case "MorphFrame":
		s.morphs += 1
	case "AnimFile":
		s.animations += 1
	case "RenderMeshFile":
		if s.mesh == "" {
			s.mesh = strings.clone(kv3.get_string(node, "filename"), r.allocator)
		}
	case "BreakPieceList":
		for piece in kv3.get_array(node, "children") {
			s.breaks ||= !kv3.get_bool(piece, "disabled")
		}
	case "BreakPieceExternal":
		if path := kv3.get_string(node, "model"); path != "" {
			append(&r.pieces, strings.clone(path, r.allocator))
		}
	}
	for child in kv3.get_array(node, "children") {
		read_source_node(r, child, loose)
	}
}
