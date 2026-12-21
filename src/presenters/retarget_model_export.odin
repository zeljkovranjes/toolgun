package presenters

import "core:fmt"
import "core:strings"

import "../usecases"

// These settings describe the imported skin, independent of any mapping or
// target. A skeleton-only animation, a static prop and an existing model
// don't take the new source-model path.
model_export_available :: proc(source: ^usecases.Retarget_Source) -> bool {
	if source.kind == .VMDL || len(source.skeleton.bones) == 0 {
		return false
	}
	for &mesh in source.meshes {
		n := len(mesh.positions)
		if n > 0 && len(mesh.joints) == n && len(mesh.weights) == n {
			return true
		}
	}
	return false
}

// Clone once for the worker. Commas and colons *inside* an entry belong to
// the model format (alternatives, remaps and namespaced bone names).
model_export_entries :: proc(input: string, allocator := context.allocator) -> []string {
	text := strings.trim_space(input)
	if text == "" {
		return nil
	}
	items := strings.split(strings.clone(text, allocator), ";", allocator)
	count := 0
	for item in items {
		if value := strings.trim_space(item); value != "" {
			items[count] = value
			count += 1
		}
	}
	return items[:count]
}

// Choosing a named slot twice replaces that assignment, not the other slots.
// For a free-form pick, complete a typed name or select a new name for editing.
model_export_assign :: proc(input, slot, separator, value, placeholder: string) -> (result: string, anchor, cursor: int) {
	text, key := input, slot
	if key != "" {
		rest, start := text, 0
		for entry in strings.split_iterator(&rest, ";") {
			name, _, _ := strings.partition(entry, separator)
			if strings.equal_fold(strings.trim_space(name), key) {
				end := start + len(entry)
				prefix := text[:start + len(name)]
				result = fmt.tprintf("%s%s%s%s", prefix, separator, value, text[end:])
				cursor = len(prefix) + len(separator) + len(value)
				return result, cursor, cursor
			}
			start += len(entry) + 1
		}
	} else {
		last := strings.last_index_byte(text, ';') + 1
		name, _, rhs := strings.partition(text[last:], separator)
		if strings.trim_space(rhs) == "" {
			key = strings.trim_space(name)
			text = text[:last]
		}
	}
	text = strings.trim_space(text)
	if text != "" {
		text = fmt.tprintf("%s%s", text, strings.has_suffix(text, ";") ? " " : "; ")
	}
	if key == "" {
		return fmt.tprintf("%s%s%s%s", text, placeholder, separator, value), len(text), len(text) + len(placeholder)
	}
	result = fmt.tprintf("%s%s%s%s", text, key, separator, value)
	return result, len(result), len(result)
}
