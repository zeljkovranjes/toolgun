// LZ4 block decoding (the block format, no frame header), as compiled s&box
// resources use it: binary KV3 buffers in one block, and its binary blobs in
// frames chained so a match may reach back into the frames before it.
package lz4

// Decodes one block from input into output[at:], returning how many bytes it
// wrote. Matches may reach back past at into output[:at] (the chained frames
// before it), as far as a match distance goes. ok is false on a damaged block.
decode :: proc(input: []byte, output: []byte, at := 0) -> (written: int, ok: bool) {
	read := 0
	out := at
	for read < len(input) {
		token := int(input[read])
		read += 1
		literals := length(input, &read, token >> 4) or_return
		if literals > len(input) - read || literals > len(output) - out {
			return 0, false
		}
		copy(output[out:], input[read:][:literals])
		read += literals
		out += literals
		if read == len(input) {
			break
		}
		if len(input) - read < 2 {
			return 0, false
		}
		distance := int(input[read]) | int(input[read + 1]) << 8
		read += 2
		n := (length(input, &read, token & 15) or_return) + 4
		if distance == 0 || distance > out || n > len(output) - out {
			return 0, false
		}
		// Byte by byte: a match may overlap what it writes.
		for _ in 0 ..< n {
			output[out] = output[out - distance]
			out += 1
		}
	}
	return out - at, true
}

@(private)
length :: proc(input: []byte, read: ^int, value: int) -> (n: int, ok: bool) {
	n = value
	if n != 15 {
		return n, true
	}
	for {
		if read^ == len(input) {
			return 0, false
		}
		next := input[read^]
		read^ += 1
		n += int(next)
		if next != 255 {
			return n, true
		}
	}
}
