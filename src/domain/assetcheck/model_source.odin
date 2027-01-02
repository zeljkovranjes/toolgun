package assetcheck

import "base:runtime"
import "core:strings"

import "../../formats/kv3"
import "../../formats/vmdl"

// What a parsed .vmdl or .vmdl_prefab holds. A list that is there can be
// empty, so its items are counted.
read_model_source :: proc(root: kv3.Value, text: string, allocator: runtime.Allocator) -> (source: Model_Source) {
	r := Source_Reader {
		source    = &source,
		prefabs   = make([dynamic]string, allocator),
		pieces    = make([dynamic]string, allocator),
		allocator = allocator,
	}
	node := kv3.get(root, "rootNode")
	r.loose = make([dynamic]kv3.Value, context.temp_allocator)
	read_source_node(&r, node)
	if base := kv3.get_string(node, "base_model_name"); base != "" {
		append(&r.prefabs, strings.clone(base, allocator))
	}
	bodies := vmdl.physics_of(node, context.temp_allocator)
	source.shapes, source.joints, source.hitboxes = vmdl.physics_shape_count(bodies), bending(bodies), len(bodies.hitboxes)
	for folder in r.loose {
		loose := vmdl.physics_of(folder, context.temp_allocator)
		source.loose_bones += vmdl.physics_shape_count(loose)
		source.shapes -= vmdl.physics_shape_count(loose)
		source.joints -= bending(loose)
	}
	source.prefabs, source.pieces = r.prefabs[:], r.pieces[:]
	dragged := vmdl.dragged_bodies(root, text, context.temp_allocator)
	source.dragged = make([]Raw_Ref, len(dragged), allocator)
	for b, i in dragged {
		source.dragged[i] = {
			text       = strings.clone(text[b.start:b.end], allocator),
			offset     = b.start,
			length     = b.end - b.start,
			line       = 1 + strings.count(text[:b.start], "\n"),
			key        = strings.clone(b.body, allocator),
			key_offset = -1,
		}
	}
	return
}

// The joints a ragdoll bends at: a weld holds two bodies as one.
@(private = "file")
bending :: proc(bodies: vmdl.Physics) -> (count: int) {
	for joint in bodies.joints {
		#partial switch joint.class {
		case .Conical, .Revolute, .Spherical:
			count += 1
		}
	}
	return
}

@(private = "file")
Source_Reader :: struct {
	source:    ^Model_Source,
	prefabs:   [dynamic]string,
	pieces:    [dynamic]string,
	// Sway's folders of loose bones.
	loose:     [dynamic]kv3.Value,
	// In a break piece: its mesh is the piece's.
	piece:     bool,
	allocator: runtime.Allocator,
}

@(private = "file")
read_source_node :: proc(r: ^Source_Reader, node: kv3.Value) {
	if node == nil || vmdl.is_disabled(node) {
		return
	}
	s := r.source
	class := kv3.get_string(node, "_class")
	switch class {
	case "Folder":
		if vmdl.sway_is_folder(node) {
			append(&r.loose, node)
		}
	case "Prefab":
		if path := kv3.get_string(node, "target_file"); path != "" {
			append(&r.prefabs, strings.clone(path, r.allocator))
		}
	case "LODGroup":
		s.lods += 1
	case "JiggleBone", "Softbody":
		s.jiggle += 1
	case "MorphFrame":
		s.morphs += 1
	case "AnimFile":
		s.animations += 1
	case "RenderMeshFile":
		if s.mesh == "" && !r.piece {
			s.mesh = strings.clone(kv3.get_string(node, "filename"), r.allocator)
		}
	case "BreakPieceList":
		for piece in kv3.get_array(node, "children") {
			s.breaks ||= !vmdl.is_disabled(piece)
		}
	case "BreakPieceExternal":
		if path := kv3.get_string(node, "model"); path != "" {
			append(&r.pieces, strings.clone(path, r.allocator))
		}
	}
	saved := r.piece
	r.piece ||= class == "BreakPieceList"
	for child in kv3.get_array(node, "children") {
		read_source_node(r, child)
	}
	r.piece = saved
}
