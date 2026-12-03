package tests

import "core:mem/virtual"
import "core:testing"

import "../src/formats/fbx"
import "../src/formats/gltf"
import "../src/formats/kv3"
import "../src/formats/model"
import "../src/formats/texture"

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
