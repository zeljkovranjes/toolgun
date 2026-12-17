package gltf

// EXT_meshopt_compression: buffer views compressed by meshoptimizer's vertex
// and index codecs, with its octahedral, quaternion and exponential filters.

import "core:encoding/json"

import "../meshopt"

// Replaces every compressed buffer view with its decoded bytes in a buffer of
// its own, so accessors read it as any other view.
@(private)
decode_meshopt_views :: proc(d: ^Document) -> (error: string) {
	buffers := make([dynamic][]byte, 0, len(d.buffers) + len(d.views))
	append(&buffers, ..d.buffers)
	for &view in d.views {
		ext := object_of(object_of(view, "extensions"), "EXT_meshopt_compression")
		if ext == nil {
			ext = object_of(object_of(view, "extensions"), "KHR_meshopt_compression")
		}
		if ext == nil {
			continue
		}
		buffer := int(number_of(ext, "buffer", 0))
		offset := int(number_of(ext, "byteOffset", 0))
		length := int(number_of(ext, "byteLength", 0))
		stride := int(number_of(ext, "byteStride", 0))
		count := int(number_of(ext, "count", 0))
		if buffer < 0 || buffer >= len(d.buffers) || offset < 0 || offset + length > len(d.buffers[buffer]) || stride <= 0 {
			return "glTF: a meshopt-compressed view points outside its buffer"
		}
		source := d.buffers[buffer][offset:][:length]
		out := make([]byte, count * stride)
		ok := false
		switch string_of(ext, "mode") {
		case "ATTRIBUTES":
			ok = meshopt.decode_vertex_buffer(out, count, stride, source)
		case "TRIANGLES":
			ok = meshopt.decode_index_buffer(out, count, stride, source)
		case "INDICES":
			ok = meshopt.decode_index_sequence(out, count, stride, source)
		}
		if !ok {
			return "glTF: a meshopt-compressed view does not decode"
		}
		switch string_of(ext, "filter") {
		case "OCTAHEDRAL":
			meshopt.filter_octahedral(out, count, stride)
		case "QUATERNION":
			meshopt.filter_quaternion(out, count)
		case "EXPONENTIAL":
			meshopt.filter_exponential(out, count * stride / 4)
		}
		object, _ := view.(json.Object)
		object["buffer"] = json.Float(f64(len(buffers)))
		object["byteOffset"] = json.Float(0)
		object["byteLength"] = json.Float(f64(len(out)))
		object["byteStride"] = json.Float(f64(stride))
		append(&buffers, out)
		view = object
	}
	d.buffers = buffers[:]
	return ""
}
