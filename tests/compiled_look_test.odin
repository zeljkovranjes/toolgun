package tests

import "core:math/linalg"
import "core:testing"

import "../src/domain"
import "../src/formats/resource"
import "../src/usecases"

// A model has the same body once for every distance it is seen from.
@(test)
compiled_models_show_one_level :: proc(t: ^testing.T) {
	testing.expect(t, resource.mesh_shown({groups = 4096, levels = 1}, 4096 | 1))
	testing.expect(t, resource.mesh_shown({groups = 1, levels = 7}, 4096 | 1))
	testing.expect(t, !resource.mesh_shown({groups = 4096, levels = 2}, 4096 | 1))
	testing.expect(t, !resource.mesh_shown({groups = 8192, levels = 1}, 4096 | 1))
}

// A bent sheet cut in two along the bend is one surface; at a right angle it is
// an edge.
@(test)
compiled_seams_do_not_show :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	bent :: proc(up: f32) -> []domain.Mesh {
		meshes := make([]domain.Mesh, 2)
		indices := make([]u32, 3)
		indices[0], indices[1], indices[2] = 0, 1, 2
		left, right := make([][3]f32, 3), make([][3]f32, 3)
		left[0], left[1], left[2] = {0, 0, 0}, {0, 1, 0}, {-1, 0, 0}
		// The other part is cut at almost the same place.
		right[0], right[1], right[2] = {-0.0001, 0, 0}, {1 - up, 0, up}, {0, 1, 0}
		meshes[0] = {positions = left, indices = indices}
		meshes[1] = {positions = right, indices = indices}
		usecases.joined_normals(meshes)
		return meshes
	}
	soft := bent(0.3)
	testing.expect(t, linalg.distance(soft[0].normals[0], soft[1].normals[0]) < 1e-3)
	hard := bent(1)
	testing.expect(t, abs(linalg.dot(hard[0].normals[0], hard[1].normals[0])) < 1e-3)
}
