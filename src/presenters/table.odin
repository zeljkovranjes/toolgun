// What the front ends show, worked out once so the CLI and the GUI say the same
// thing: report rows and text, JSON, tables and formatted values.
package presenters

import "core:fmt"
import "core:slice"
import "core:strings"

// A table row that outlives the call making it.
row :: proc(cells: ..string) -> []string {
	return slice.clone(cells, context.temp_allocator)
}

// Lines of rows with each column but the last padded to its widest cell.
format_table :: proc(rows: [][]string, indent := "") -> string {
	widths: [8]int
	for r in rows {
		for cell, i in r[:len(r) - 1] {
			widths[i] = max(widths[i], strings.rune_count(cell))
		}
	}
	out := strings.builder_make(context.temp_allocator)
	for r in rows {
		line := strings.builder_make(context.temp_allocator)
		strings.write_string(&line, indent)
		for cell, i in r {
			strings.write_string(&line, cell)
			if i < len(r) - 1 {
				for _ in 0 ..< widths[i] - strings.rune_count(cell) + 2 {
					strings.write_byte(&line, ' ')
				}
			}
		}
		strings.write_string(&out, strings.trim_right_space(strings.to_string(line)))
		strings.write_byte(&out, '\n')
	}
	return strings.to_string(out)
}

plural :: proc(count: int, one, many: string) -> string {
	return fmt.tprintf("%d %s", count, count == 1 ? one : many)
}
