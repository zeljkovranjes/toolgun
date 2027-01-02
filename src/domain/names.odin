package domain

// How much of what all names of a list begin with can be left out: up to the
// last mark in it that parts a name, so that no word is cut.
shared_name_start :: proc "contextless" (common: string) -> int {
	for i := len(common) - 1; i >= 2; i -= 1 {
		switch common[i] {
		case '|', ':', '/', '\\':
			return i + 1
		}
	}
	return 0
}
