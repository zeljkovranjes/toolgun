package tests

import "core:mem/virtual"
import "core:testing"

import "../src/formats/fbx"
import "../src/formats/gltf"
import "../src/formats/kv3"
import "../src/formats/model"
import "../src/formats/texture"

@(test)
rig_fbx_uses_skin_bind_pose_and_excludes_wire_controls :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	// Child comes first, saved at x=2 but bound at x=8. The only
	// visible object is an edge widget, so the surface must stay shown.
	source := `Objects: {
    Geometry: 1, "Geometry::widget", "Mesh" {
        Vertices: *6 { a: 0,-300,0, 0,300,0 }
        PolygonVertexIndex: *0 { a: }
    }
    Model: 2, "Model::widget", "Mesh" {}
    Geometry: 3, "Geometry::body", "Mesh" {
        Vertices: *9 { a: 0,0,0, 8,0,0, 8,1,0 }
        PolygonVertexIndex: *3 { a: 0,1,-3 }
    }
    Model: 4, "Model::body", "Mesh" {
        Properties70: {
            P: "Visibility", "Visibility", "", "A", 0
        }
    }
    Model: 5, "Model::wrist", "LimbNode" {
        Properties70: {
            P: "Lcl Translation", "Lcl Translation", "", "A", 2,0,0
        }
    }
    Model: 6, "Model::arm", "LimbNode" {}
    Deformer: 7, "Deformer::Skin", "Skin" {}
    Deformer: 8, "SubDeformer::arm", "Cluster" {
        Indexes: *1 { a: 0 }
        Weights: *1 { a: 1 }
        Transform: *16 { a: 1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1 }
    }
    Deformer: 9, "SubDeformer::wrist", "Cluster" {
        Indexes: *2 { a: 1,2 }
        Weights: *2 { a: 1,1 }
        Transform: *16 { a: 1,0,0,0, 0,1,0,0, 0,0,1,0, -8,0,0,1 }
    }
}
Connections: {
    C: "OO", 1,2
    C: "OO", 3,4
    C: "OO", 5,6
    C: "OO", 7,3
    C: "OO", 8,7
    C: "OO", 9,7
    C: "OO", 6,8
    C: "OO", 5,9
}
`
	c, err := fbx.read_character(transmute([]byte)source, "posed", "")
	if !testing.expect(t, err == "", err) || !testing.expect(t, len(c.meshes) == 1 && len(c.existing_skin) == 1 && len(c.existing_skin[0]) == 3) {
		return
	}
	testing.expect(t, !c.meshes[0].hidden)
	joint := c.existing_bones[c.existing_skin[0][1].joints[0]]
	testing.expect_value(t, joint.name, "wrist")
	testing.expect_value(t, joint.position, c.meshes[0].vertices[1])
	testing.expect_value(t, c.existing_bones[joint.parent].name, "arm")
}

// A written FBX parses back to the same nodes and property bytes.
@(test)
fbx_write_parses_back :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	values := []f64{1, 2.5, -3}
	indexes := []i32{0, 1, ~i32(2)}
	child := fbx.Node{name = "Vertices", props = {fbx.make_f64s(values), fbx.make_i32s(indexes)}}
	node := fbx.Node{name = "Geometry", props = {fbx.make_i64(42), fbx.make_string("Geometry::body"), fbx.make_bool(true), fbx.make_f64(0.5)}, children = {child}}
	data, error := fbx.write({children = {node}})
	testing.expect_value(t, error, "")
	root, parse_error := fbx.parse(data)
	testing.expect_value(t, parse_error, "")
	back, ok := fbx.child(root, "Geometry")
	testing.expect(t, ok, "the node reads back")
	testing.expect_value(t, fbx.prop_int(back, 0), 42)
	testing.expect_value(t, fbx.prop_string(back, 1), "Geometry::body")
	testing.expect_value(t, fbx.prop_f64(back, 3), 0.5)
	vertices, _ := fbx.child(back, "Vertices")
	array := fbx.node_array(vertices)
	testing.expect_value(t, array.count, 3)
	testing.expect_value(t, fbx.element(array, 2), -3)
}

@(test)
glb_container_pads_chunks :: proc(t: ^testing.T) {
	out := gltf.write_glb(transmute([]byte)string(`{"a":1}`), {1, 2, 3}, context.temp_allocator)
	testing.expect_value(t, len(out) % 4, 0)
	testing.expect_value(t, string(out[:4]), "glTF")
	testing.expect_value(t, out[20 + 7], ' ')
}


@(test)
kv3_writes_shipped_style_and_reads_back :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	text := `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:generic:version{7412167c-06e9-4698-aff2-e63eb59037e7} -->
{ a = 1 b = 1.0 c = 0.00001 d = [ 1, 2.5 ] e = [ { x = "q\"" } ] "odd key" = null f = 1e20 }`
	root, error := kv3.parse(text)
	testing.expect_value(t, error, "")
	out, write_error := kv3.serialize(kv3.header_of(text), root)
	testing.expect_value(t, write_error, "")
	want := "<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:generic:version{7412167c-06e9-4698-aff2-e63eb59037e7} -->\r\n{\r\n\ta = 1\r\n\tb = 1.0\r\n\tc = 1E-05\r\n\td = [ 1, 2.5 ]\r\n\te = \r\n\t[\r\n\t\t{\r\n\t\t\tx = \"q\\\"\"\r\n\t\t},\r\n\t]\r\n\t\"odd key\" = null\r\n\tf = 1E+20\r\n}\r\n"
	testing.expect_value(t, out, want)
	again, again_error := kv3.parse(out)
	testing.expect_value(t, again_error, "")
	testing.expect_value(t, kv3.get(again, "a").(i64), 1)
	testing.expect_value(t, kv3.get(again, "b").(f64), 1)
}

@(test)
png_encoding_decodes_to_the_same_pixels :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	img := model.Image {
		width  = 37,
		height = 21,
		pixels = make([]u8, 37 * 21 * 4),
	}
	for &p, i in img.pixels {
		p = u8((i * 7 + i / 148 * 13) % 251)
	}
	data := texture.encode_png(img)
	back, ok := texture.decode(data, "x.png", 1 << 20)
	testing.expect(t, ok, "the PNG decodes")
	testing.expect_value(t, back.width, 37)
	testing.expect_value(t, back.height, 21)
	same := true
	for p, i in img.pixels {
		same &&= back.pixels[i] == p
	}
	testing.expect(t, same, "every pixel survives")
}
