package gltf

// A GLB container: the 12-byte header, the JSON chunk padded with spaces and
// the binary chunk padded with zeros, each to four bytes.
write_glb :: proc(json, bin: []byte, allocator := context.allocator) -> []byte {
	json_length := (len(json) + 3) &~ 3
	bin_length := (len(bin) + 3) &~ 3
	total := 12 + 8 + json_length + 8 + bin_length
	out := make([]byte, total, allocator)
	put :: proc(out: []byte, at: int, v: u32) {
		b := transmute([4]byte)u32le(v)
		copy(out[at:], b[:])
	}
	put(out, 0, 0x46546c67)
	put(out, 4, 2)
	put(out, 8, u32(total))
	put(out, 12, u32(json_length))
	put(out, 16, 0x4e4f534a)
	copy(out[20:], json)
	for i in 20 + len(json) ..< 20 + json_length {
		out[i] = ' '
	}
	at := 20 + json_length
	put(out, at, u32(bin_length))
	put(out, at + 4, 0x004e4942)
	copy(out[at + 8:], bin)
	return out
}
