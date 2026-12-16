// Stable Toolgun versions, shared by the update check and the installer.
package version

import "core:strings"

@(private)
parts :: proc(text: string) -> [3]string {
	major, _, rest := strings.partition(text, ".")
	minor, _, patch := strings.partition(rest, ".")
	return {major, minor, patch}
}

// Only major.minor.patch, without the tag's leading v.
valid :: proc(text: string) -> bool {
	for part in parts(text) {
		if part == "" || (len(part) > 1 && part[0] == '0') {
			return false
		}
		for c in transmute([]byte)part {
			if c < '0' || c > '9' {
				return false
			}
		}
	}
	return true
}

// Compare two valid versions. Without leading zeros, comparing digit counts
// first gives numeric order without overflowing on a large component.
newer :: proc(candidate, current: string) -> bool {
	installed := parts(current)
	for part, i in parts(candidate) {
		if len(part) != len(installed[i]) {
			return len(part) > len(installed[i])
		}
		if part != installed[i] {
			return part > installed[i]
		}
	}
	return false
}
