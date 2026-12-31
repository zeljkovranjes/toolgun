package vmdl

import "core:strings"

import "../kv3"

// A mesh file a model draws, and the one it draws instead.
Render_Swap :: struct {
	from, to: string,
}

// The model with its RenderMeshFiles drawing other files. All else in it stays
// as it is. found says which of the swaps the model's own text had.
swap_render_files :: proc(text: string, swaps: []Render_Swap, allocator := context.allocator) -> (result: string, found: []bool, error: string) {
	context.allocator = allocator
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return "", nil, parse_error
	}
	found = make([]bool, len(swaps))
	edits := make([dynamic]Edit, context.temp_allocator)
	walk :: proc(text: string, node: kv3.Value, swaps: []Render_Swap, found: []bool, edits: ^[dynamic]Edit) -> bool {
		for item in kv3.get_array(node, "children") {
			if kv3.get_string(item, "_class") == "RenderMeshFile" {
				value, member, has := member_of(item, "filename")
				name, is_text := value.(string)
				for swap, i in swaps {
					if !has || !is_text || !strings.equal_fold(name, swap.from) {
						continue
					}
					start, end := kv3.member_span(text, member) or_return
					quoted := strings.concatenate({"\"", swap.to, "\""}, context.temp_allocator)
					append(edits, Edit{start, end, quoted})
					found[i] = true
					break
				}
			}
			walk(text, item, swaps, found, edits) or_return
		}
		return true
	}
	if !walk(text, kv3.get(root, "rootNode"), swaps, found, &edits) {
		return "", nil, "VMDL: a mesh file's name cannot be located"
	}
	return len(edits) > 0 ? apply(text, edits[:]) : strings.clone(text), found, ""
}
