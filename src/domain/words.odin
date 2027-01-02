package domain

import "core:strings"

// The word of a list that a mistyped one was most likely meant to be, "" when
// none is near: one letter wrong, missing, too many or in its neighbour's place
// for every three there are, or the only word it is the beginning of.
nearest_word :: proc(word: string, among: []string) -> string {
	LONGEST :: 48
	typed := strings.to_lower(word, context.temp_allocator)
	if len(typed) < 2 || len(typed) >= LONGEST {
		return ""
	}
	least := max(1, len(typed) / 3) + 1
	nearest, begun := "", ""
	begins := 0
	for name in among {
		meant := strings.to_lower(name, context.temp_allocator)
		if meant == "" || len(meant) >= LONGEST {
			continue
		}
		if len(typed) >= 3 && strings.has_prefix(meant, typed) && name != begun {
			begun = name
			begins += 1
		}
		// The steps from the beginning of one to the beginning of the other, a
		// row for each letter typed and the two before it.
		rows: [3][LONGEST]int
		for &n, k in rows[0][:len(meant) + 1] {
			n = k
		}
		for i in 1 ..= len(typed) {
			row, above, before := &rows[i % 3], &rows[(i + 2) % 3], &rows[(i + 1) % 3]
			row[0] = i
			for k in 1 ..= len(meant) {
				row[k] = min(above[k] + 1, row[k - 1] + 1, above[k - 1] + (typed[i - 1] == meant[k - 1] ? 0 : 1))
				if i > 1 && k > 1 && typed[i - 1] == meant[k - 2] && typed[i - 2] == meant[k - 1] {
					row[k] = min(row[k], before[k - 2] + 1)
				}
			}
		}
		if steps := rows[len(typed) % 3][len(meant)]; steps < least {
			nearest, least = name, steps
		}
	}
	return nearest == "" && begins == 1 ? begun : nearest
}
