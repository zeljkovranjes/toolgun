// Face shapes: the shapes a source offers, from its meshes' morph targets
// (one shape per name across meshes, as ARKit heads keep eyes, teeth and skin
// apart under the same names) or a VRM's expressions.
package domain

import "core:math/linalg"

import "../formats/model"

Expression :: model.Expression

// The source's shapes: its expressions when it has any (VRM), else every
// named morph that moves something.
face_source_shapes :: proc(meshes: []Mesh, expressions: []Expression, allocator := context.allocator) -> []Face_Source_Shape {
	context.allocator = allocator
	shapes := make([dynamic]Face_Source_Shape)
	if len(expressions) > 0 {
		for e in expressions {
			s := Face_Source_Shape{name = e.name, deltas = make([][][3]f32, len(meshes))}
			for b in e.binds {
				morph := meshes[b.mesh].morphs[b.morph]
				if s.deltas[b.mesh] == nil {
					s.deltas[b.mesh] = make([][3]f32, len(meshes[b.mesh].positions))
				}
				for d, v in morph.deltas {
					if v < len(s.deltas[b.mesh]) {
						s.deltas[b.mesh][v] += d * b.weight
					}
				}
			}
			moved := false
			for d in s.deltas {
				moved ||= d != nil && deltas_move(d)
			}
			if moved {
				append(&shapes, s)
			}
		}
		return shapes[:]
	}
	index := make(map[string]int, 64, context.temp_allocator)
	for m, mi in meshes {
		for morph in m.morphs {
			if len(morph.deltas) != len(m.positions) || !deltas_move(morph.deltas) {
				continue
			}
			k, seen := index[morph.name]
			if !seen {
				k = len(shapes)
				index[morph.name] = k
				append(&shapes, Face_Source_Shape{name = morph.name, deltas = make([][][3]f32, len(meshes))})
			}
			shapes[k].deltas[mi] = morph.deltas
		}
	}
	return shapes[:]
}

@(private = "file")
deltas_move :: proc(deltas: [][3]f32) -> bool {
	for d in deltas {
		if linalg.length2(d) > 1e-12 {
			return true
		}
	}
	return false
}
