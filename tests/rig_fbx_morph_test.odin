package tests

import "core:mem/virtual"
import "core:slice"
import "core:testing"

import "../src/domain"
import "../src/formats/fbx"

@(test)
rig_fbx_morphs_roundtrip_sparse_seams_and_skin :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// The first polygon starts at control point 2; a UV seam gives that
	// point two render vertices. Point 1 only changes its normal on smile.
	character := domain.Rig_Character{
		name = "face",
		meshes = {
			{
				name = "head",
				vertices = {{1, 20, 3}, {5, 20, 3}, {5, 24, 3}, {1, 24, 3}},
				triangles = {2, 3, 0, 0, 1, 2},
				uv_sets = {{values = {{1, 1}, {0, 1}, {0, 0}, {0, 0}, {1, 0}, {.5, 1}}}},
				morphs = {
					{
						name = "smile.L",
						deltas = {{}, {}, {.25, 1, -.5}, {-2, .5, 0}},
						normal_deltas = {{}, {1, 0, -1}, {0, 1, -1}, {}},
					},
					{name = "smile.R", deltas = {{.75, -.5, 0}, {}, {}, {}}},
				},
			},
			{name = "hat", vertices = {{1, 25, 3}, {5, 25, 3}, {3, 27, 3}}, triangles = {0, 1, 2}},
		},
	}
	rig := domain.Rig_Generated{
		bones = {{role = "Head", name = "head_bone", parent = -1, position = {5, 20, 2}, rotation = 1, deform = true}},
		weights = make(domain.Rig_Weights, len(character.meshes)),
	}
	weight := []domain.Rig_Influence{{0, 1}}
	for mesh, part in character.meshes {
		rig.weights[part] = make([][]domain.Rig_Influence, len(mesh.vertices))
		for &row in rig.weights[part] {
			row = weight
		}
	}
	neutral := [4][3]f32{{1, 20, 3}, {5, 20, 3}, {5, 24, 3}, {1, 24, 3}}
	left := [4][3]f32{{1, 20, 3}, {5, 20, 3}, {5.25, 25, 2.5}, {-1, 24.5, 3}}
	right := [4][3]f32{{1.75, 19.5, 3}, {5, 20, 3}, {5, 24, 3}, {1, 24, 3}}
	for skin in ([2]^domain.Rig_Generated{nil, &rig}) {
		data, error := domain.rig_export_fbx(&character, skin, nil)
		if !testing.expect(t, error == "", error) {
			return
		}
		back, import_error := fbx.read_character(data, "face", "")
		if !testing.expect(t, import_error == "", import_error) || !testing.expect(t, len(back.meshes) == 2) {
			return
		}
		testing.expect_value(t, len(back.meshes[1].morphs), 0)
		testing.expect(t, slice.equal(back.meshes[1].vertices, character.meshes[1].vertices))
		head := back.meshes[0]
		if !testing.expect(t, len(head.morphs) == 2 && len(head.vertices) == 4) {
			return
		}
		testing.expect_value(t, head.morphs[0].name, "smile.L")
		testing.expect_value(t, head.morphs[1].name, "smile.R")
		testing.expect(t, slice.equal(head.morphs[0].normal_deltas, character.meshes[0].morphs[0].normal_deltas))
		testing.expect_value(t, len(head.morphs[1].normal_deltas), 0)
		for p, i in head.vertices {
			testing.expect_value(t, p, neutral[i])
			testing.expect_value(t, p + head.morphs[0].deltas[i], left[i])
			testing.expect_value(t, p + head.morphs[1].deltas[i], right[i])
		}

		scene, read_error := fbx.read(data, allow_static = skin == nil)
		if !testing.expect(t, read_error == "", read_error) || !testing.expect(t, len(scene.meshes) == 2) {
			return
		}
		testing.expect_value(t, len(scene.meshes[1].morphs), 0)
		mesh := scene.meshes[0]
		if !testing.expect(t, len(mesh.morphs) == 2 && len(mesh.positions) == 5) {
			return
		}
		testing.expect_value(t, mesh.morphs[0].name, "smile.L")
		testing.expect_value(t, mesh.morphs[1].name, "smile.R")
		for point, v in ([5]int{2, 3, 0, 1, 2}) {
			p := mesh.positions[v]
			testing.expect_value(t, p, neutral[point])
			testing.expect_value(t, p + mesh.morphs[0].deltas[v], left[point])
			testing.expect_value(t, p + mesh.morphs[1].deltas[v], right[point])
			testing.expect_value(t, mesh.morphs[0].normal_deltas[v], character.meshes[0].morphs[0].normal_deltas[point])
		}
	}
}

@(test)
rig_fbx_morphs_transform_offsets_not_origins :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// A reflected Z-up file in decimetres. Both translations affect the
	// neutral position, neither the offset. The normal is dimensionless.
	source := `
GlobalSettings: {
    Properties70: {
        P: "UpAxis", "int", "", "", 2
        P: "FrontAxis", "int", "", "", 1
        P: "FrontAxisSign", "int", "", "", -1
        P: "CoordAxisSign", "int", "", "", -1
        P: "UnitScaleFactor", "double", "", "", 10
    }
}
Objects: {
    Model: 1, "Model::head", "Mesh" {
        Properties70: {
            P: "Lcl Translation", "Lcl Translation", "", "A", 7,-1,4
            P: "Lcl Scaling", "Lcl Scaling", "", "A", 2,2,2
            P: "GeometricTranslation", "Vector3D", "", "", 1,2,3
        }
    }
    Geometry: 2, "Geometry::head", "Mesh" {
        Vertices: *9 { a: 0,0,0, 1,0,0, 1,2,3 }
        PolygonVertexIndex: *3 { a: 0,1,-3 }
        LayerElementNormal: 0 {
            MappingInformationType: "ByControlPoint"
            ReferenceInformationType: "Direct"
            Normals: *9 { a: 0,0,1, 0,0,1, 0,0,1 }
        }
    }
    Deformer: 3, "Deformer::blendShape1", "BlendShape" {}
    Deformer: 4, "SubDeformer::blendShape1.smile.L", "BlendShapeChannel" { DeformPercent: 42 }
    Geometry: 5, "Geometry::smile.L", "Shape" {
        Indexes: *1 { a: 2 }
        Vertices: *3 { a: 0.5,-1,2 }
        Normals: *3 { a: 0,1,-1 }
    }
}
Connections: {
    C: "OO", 2,1
    C: "OO", 3,2
    C: "OO", 4,3
    C: "OO", 5,4
}
`
	character, error := fbx.read_character(transmute([]byte)source, "face", "")
	if !testing.expect(t, error == "", error) || !testing.expect(t, len(character.meshes) == 1 && len(character.meshes[0].morphs) == 1) {
		return
	}
	mesh := character.meshes[0]
	shape := mesh.morphs[0]
	testing.expect_value(t, shape.name, "smile.L")
	testing.expect_value(t, mesh.vertices[2], [3]f32{-110, 160, -70})
	testing.expect_value(t, mesh.vertices[2] + shape.deltas[2], [3]f32{-120, 200, -50})
	testing.expect_value(t, shape.deltas[1], [3]f32{})
	testing.expect_value(t, shape.normal_deltas[2], [3]f32{0, -1, -1})
}
