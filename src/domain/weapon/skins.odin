package weapon

import "core:fmt"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

// Another look for a weapon: images in place of its own, a colour over it,
// or both. The weapon's own look is always the first.
Skin :: struct {
	name:     string,
	// An image, or a folder of images matched to the materials by name; ""
	// for the weapon's own images.
	source:   string,
	tint:     Vec3,
	// The one material it changes, "" for all that it fits.
	material: string,
	// The look the weapon starts with.
	first:    bool,
}

SKIN_WHITE :: Vec3{1, 1, 1}

// "Gold=gold.png;Worn=textures/worn,tint=0.8 0.8 0.8;Red=tint=1 0.2 0.2,material=Body,first".
// A path with a comma or semicolon in it stands in double quotes.
skins_parse :: proc(text: string, allocator := context.allocator) -> (list: [dynamic]Skin, error: string) {
	list = make([dynamic]Skin, allocator)
	if strings.equal_fold(strings.trim_space(text), "none") {
		return
	}
	for piece in split_quoted(text, ';') {
		one := strings.trim_space(piece)
		if one == "" {
			continue
		}
		name, equals, rest := strings.partition(one, "=")
		name = strings.trim_space(name)
		if equals == "" || name == "" || strings.trim_space(rest) == "" {
			return {}, fmt.tprintf("'%s' is not a skin and what it changes, such as Gold=gold.png or Red=tint=1 0.2 0.2", one)
		}
		skin := Skin{name = strings.clone(name, allocator), tint = SKIN_WHITE}
		for setting in split_quoted(rest, ',') {
			given := strings.trim_space(setting)
			key, _, value := strings.partition(given, "=")
			switch strings.trim_space(key) {
			case "tint":
				parts := strings.fields(value, context.temp_allocator)
				ok := len(parts) == 3
				for part, i in parts {
					if i < 3 {
						v, read := strconv.parse_f32(part)
						ok &&= read && v >= 0 && v <= 1
						skin.tint[i] = v
					}
				}
				if !ok {
					return {}, fmt.tprintf("tint is three numbers from 0 to 1, such as 1 0.2 0.2, not '%s'", value)
				}
			case "material":
				skin.material = strings.clone(strings.trim_space(value), allocator)
			case "first":
				skin.first = true
			case:
				skin.source = strings.clone(strings.trim(given, "\""), allocator)
			}
		}
		if skin.source == "" && skin.tint == SKIN_WHITE {
			return {}, fmt.tprintf("the skin '%s' changes nothing: give it an image, a folder or a tint", name)
		}
		if skin_index(list[:], name) >= 0 || strings.equal_fold(name, SKIN_OWN) {
			return {}, fmt.tprintf("two skins are called '%s'", name)
		}
		append(&list, skin)
	}
	return
}

// The weapon's own look, by the name the game shows for it.
SKIN_OWN :: "Standard"

skin_index :: proc(list: []Skin, name: string) -> int {
	for skin, i in list {
		if strings.equal_fold(skin.name, name) {
			return i
		}
	}
	return -1
}

// A skin of an image or a folder, named after it.
skin_from_file :: proc(path: string, list: []Skin, allocator := context.allocator) -> Skin {
	stem := filepath.stem(path)
	if _, set, ok := texture_map_of(image_stem(path)); ok && is_image_file(path) {
		stem = set
	}
	return {name = skin_name_free(list, stem != "" ? stem : "Skin", allocator), source = strings.clone(path, allocator), tint = SKIN_WHITE}
}

// The name, with a number after it when a skin has it already.
skin_name_free :: proc(list: []Skin, name: string, allocator := context.allocator) -> string {
	free := name
	for n := 2; skin_index(list, free) >= 0 || strings.equal_fold(free, SKIN_OWN); n += 1 {
		free = fmt.tprintf("%s %d", name, n)
	}
	return strings.clone(free, allocator)
}
