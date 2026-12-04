package weapon

import "core:path/filepath"
import "core:slice"
import "core:strings"

// ---- texture sets for materials with dead links (toolgun's extension) ----------------------------
//
// Asset packs often ship a model whose materials have generic names
// (Material.001, Default_OBJ) and link textures by paths from the author's
// machine, beside a textures folder named after the weapon instead
// (remington_col.png, remington_normal.png, remington.vmat). Such a material
// finds no texture by link or by name. This matches it to a texture set:
// the images that share a stem before a map suffix, or the textures a
// .vmat, Unity .mat or .json beside them names.

Texture_Map :: enum u8 {
	Color,
	Normal,
	Rough,
	Metal,
	Occlusion,
	Emissive,
	Opacity,
	// Occlusion, roughness and metalness packed in R, G and B (glTF's order).
	Packed,
}

Texture_Set :: struct {
	// The stem the images share ("remington"), or the material file's stem.
	name:   string,
	// Distinctive lower-case tokens of the name, plural "s" dropped.
	tokens: []string,
	maps:   [Texture_Map]string,
	// From a .vmat, .mat or .json rather than from file names.
	listed: bool,
}

// A material that needs a texture set.
Texture_Set_Need :: struct {
	// The material's own name and the stems its dead links name.
	keys:      []string,
	// The names of the meshes that use it: weaker, as a weapon's meshes
	// often all carry its name.
	meshes:    []string,
	triangles: int,
}

Texture_Set_Match :: struct {
	set:    int,
	// How it was matched, for the notes.
	reason: string,
}

// Suffixes by map, longest first within each so "_normal" wins over "_n".
@(private = "file")
SET_SUFFIXES := [Texture_Map][]string {
	.Color     = {"_basecolor", "_base_color", "_albedo", "_diffuse", "_colour", "_color", "_diff", "_col", "_alb", "_bc", "_d"},
	.Normal    = {"_normal_opengl", "_normal_directx", "_normalmap", "_normal", "_norm", "_nrm", "_nor", "_nm", "_n"},
	.Rough     = {"_roughness", "_rough", "_rgh", "_r"},
	.Metal     = {"_metalness", "_metallic", "_metal", "_mtl", "_m"},
	.Occlusion = {"_ambientocclusion", "_occlusion", "_ao"},
	.Emissive  = {"_selfillum", "_emissive", "_emission", "_illum", "_glow", "_e"},
	.Opacity   = {"_opacity", "_alpha", "_a"},
	.Packed    = {"_mrao", "_orm", "_arm"},
}

// Tokens that never tell two sets apart.
@(private = "file")
GENERIC_TOKENS := [?]string{"material", "mat", "default", "obj", "mesh", "model", "low", "high", "lp", "hp", "lod", "tex", "texture", "textures", "t", "m", "mi", "png", "tga", "jpg", "jpeg", "dds", "base", "color", "map", "opengl", "directx"}

IMAGE_FILE_EXTENSIONS := [?]string{".png", ".jpg", ".jpeg", ".tga", ".dds", ".webp", ".bmp", ".psd"}

is_image_file :: proc(path: string) -> bool {
	ext := strings.to_lower(filepath.ext(path), context.temp_allocator)
	return slice.contains(IMAGE_FILE_EXTENSIONS[:], ext)
}

// A file name's stem without every image extension ("T_x_D.tga.png" is T_x_D).
image_stem :: proc(path: string) -> string {
	s := filepath.base(path)
	for {
		ext := filepath.ext(s)
		if ext == "" || !slice.contains(IMAGE_FILE_EXTENSIONS[:], strings.to_lower(ext, context.temp_allocator)) {
			return s
		}
		s = s[:len(s) - len(ext)]
	}
}

// Which map a stem names and the set's stem before its suffix.
texture_map_of :: proc(stem: string) -> (kind: Texture_Map, set: string, ok: bool) {
	lower := strings.to_lower(strings.trim_right(stem, "0123456789."), context.temp_allocator)
	best := 0
	for suffixes, k in SET_SUFFIXES {
		for s in suffixes {
			if len(s) > best && len(lower) > len(s) && strings.has_suffix(lower, s) {
				kind, set, ok, best = k, stem[:len(lower) - len(s)], true, len(s)
			}
		}
	}
	return
}

// Lower-case distinctive tokens, a plural "s" dropped (gloves and glove).
set_tokens :: proc(name: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, allocator)
	for t in split_tokens(name, context.temp_allocator) {
		if slice.contains(GENERIC_TOKENS[:], t) || strings.trim_left(t, "0123456789") == "" {
			continue
		}
		w := t
		if len(w) > 3 && strings.has_suffix(w, "s") && !strings.has_suffix(w, "ss") {
			w = w[:len(w) - 1]
		}
		if !slice.contains(out[:], w) {
			append(&out, strings.clone(w, allocator))
		}
	}
	return out[:]
}

// The images grouped by the stem before their map suffix; an image with no
// known suffix is a colour map of its own set.
texture_sets_from_images :: proc(images: []string, allocator := context.allocator) -> [dynamic]Texture_Set {
	sets := make([dynamic]Texture_Set, allocator)
	sorted := slice.clone(images, context.temp_allocator)
	slice.sort(sorted)
	for path in sorted {
		stem := image_stem(path)
		kind, name, ok := texture_map_of(stem)
		if !ok {
			kind, name = .Color, stem
		}
		tokens := set_tokens(name, allocator)
		if len(tokens) == 0 {
			continue
		}
		index := -1
		for s, i in sets {
			if !s.listed && slice.equal(s.tokens, tokens) {
				index = i
				break
			}
		}
		if index < 0 {
			append(&sets, Texture_Set{name = strings.clone(name, allocator), tokens = tokens})
			index = len(sets) - 1
		}
		if sets[index].maps[kind] == "" {
			sets[index].maps[kind] = strings.clone(path, allocator)
		}
	}
	return sets
}

// The images a .vmat names, by the Texture* keys, matched by file name
// against images (links in a .vmat are project paths of another project).
texture_set_from_vmat :: proc(name, text: string, images: []string, allocator := context.allocator) -> (set: Texture_Set, ok: bool) {
	KEYS :: [?]struct {
		key:  string,
		kind: Texture_Map,
	}{{"texturecolor", .Color}, {"texturenormal", .Normal}, {"textureroughness", .Rough}, {"texturemetalness", .Metal}, {"textureambientocclusion", .Occlusion}, {"textureselfillummask", .Emissive}, {"texturetranslucency", .Opacity}}
	set = {name = strings.clone(name, allocator), tokens = set_tokens(name, allocator), listed = true}
	it := text
	for raw in strings.split_lines_iterator(&it) {
		line := strings.trim_space(raw)
		fields := quoted_or_bare_fields(line)
		if len(fields) < 2 {
			continue
		}
		key := strings.to_lower(fields[0], context.temp_allocator)
		for k in KEYS {
			if key == k.key {
				if found := image_named(images, fields[1]); found != "" {
					set.maps[k.kind] = strings.clone(found, allocator)
					ok = true
				}
			}
		}
	}
	return set, ok && set.maps[.Color] != ""
}

// The images a Unity .mat names through its textures' .meta guids
// (guids: guid to image path).
texture_set_from_unity_mat :: proc(name, text: string, guids: map[string]string, allocator := context.allocator) -> (set: Texture_Set, ok: bool) {
	set = {name = strings.clone(name, allocator), tokens = set_tokens(name, allocator), listed = true}
	current := ""
	it := text
	for raw in strings.split_lines_iterator(&it) {
		line := strings.trim_space(raw)
		if strings.has_prefix(line, "- _") && strings.has_suffix(line, ":") {
			current = strings.to_lower(line[3:len(line) - 1], context.temp_allocator)
			continue
		}
		g := strings.index(line, "guid:")
		if current == "" || !strings.has_prefix(line, "m_Texture:") || g < 0 {
			continue
		}
		guid := strings.trim_space(line[g + 5:])
		if e := strings.index_any(guid, ", }"); e >= 0 {
			guid = guid[:e]
		}
		path, has := guids[guid]
		if !has {
			continue
		}
		kind: Texture_Map
		switch current {
		case "maintex", "basemap", "basecolormap", "albedomap", "diffusemap":
			kind = .Color
		case "bumpmap", "normalmap":
			kind = .Normal
		case "metallicglossmap", "metallicmap":
			kind = .Metal
		case "occlusionmap":
			kind = .Occlusion
		case "emissionmap", "emissivecolormap":
			kind = .Emissive
		case "roughnessmap", "specglossmap":
			kind = .Rough
		case "maskmap":
			kind = .Packed
		case:
			continue
		}
		if set.maps[kind] == "" {
			set.maps[kind] = strings.clone(path, allocator)
			ok = true
		}
	}
	return set, ok && set.maps[.Color] != ""
}

// The images a .json names: string values that are image file names, the
// map told by the key (or the file name's suffix).
texture_set_from_json_strings :: proc(name: string, pairs: [][2]string, images: []string, allocator := context.allocator) -> (set: Texture_Set, ok: bool) {
	set = {name = strings.clone(name, allocator), tokens = set_tokens(name, allocator), listed = true}
	for p in pairs {
		found := image_named(images, p[1])
		if found == "" {
			continue
		}
		key := strings.to_lower(p[0], context.temp_allocator)
		kind, _, has := texture_map_of(image_stem(found))
		switch {
		case strings.contains(key, "normal") || strings.contains(key, "bump"):
			kind, has = .Normal, true
		case strings.contains(key, "rough"):
			kind, has = .Rough, true
		case strings.contains(key, "metal"):
			kind, has = .Metal, true
		case strings.contains(key, "occlusion") || key == "ao":
			kind, has = .Occlusion, true
		case strings.contains(key, "emiss") || strings.contains(key, "illum"):
			kind, has = .Emissive, true
		case strings.contains(key, "color") || strings.contains(key, "albedo") || strings.contains(key, "diffuse"):
			kind, has = .Color, true
		}
		if has && set.maps[kind] == "" {
			set.maps[kind] = strings.clone(found, allocator)
			ok = true
		}
	}
	return set, ok && set.maps[.Color] != ""
}

@(private = "file")
image_named :: proc(images: []string, link: string) -> string {
	base := filepath.base(strings.trim_space(strings.trim(link, "\"")))
	if base == "" {
		return ""
	}
	for i in images {
		if strings.equal_fold(filepath.base(i), base) {
			return i
		}
	}
	stem := image_stem(base)
	for i in images {
		if strings.equal_fold(image_stem(i), stem) {
			return i
		}
	}
	return ""
}

@(private = "file")
quoted_or_bare_fields :: proc(line: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	i := 0
	for i < len(line) {
		for i < len(line) && (line[i] == ' ' || line[i] == '\t') {
			i += 1
		}
		if i >= len(line) {
			break
		}
		if line[i] == '"' {
			j := strings.index_byte(line[i + 1:], '"')
			if j < 0 {
				break
			}
			append(&out, line[i + 1:i + 1 + j])
			i += j + 2
		} else {
			j := i
			for j < len(line) && line[j] != ' ' && line[j] != '\t' {
				j += 1
			}
			append(&out, line[i:j])
			i = j
		}
	}
	return out[:]
}

// How well a key names a set: every set token among the key's tokens; an
// exact match beats a set named by a part of the key. 0 when it does not.
@(private = "file")
key_match :: proc(key_tokens, set_tokens: []string) -> int {
	if len(set_tokens) == 0 || len(key_tokens) == 0 {
		return 0
	}
	for t in set_tokens {
		if !slice.contains(key_tokens, t) {
			return 0
		}
	}
	return len(set_tokens) * 10 + (len(set_tokens) == len(key_tokens) ? 5 : 0)
}

// Listed sets name the same images as the sets grouped by name: a set is
// taken too when a taken set shares its colour map.
@(private = "file")
set_taken :: proc(sets: []Texture_Set, taken: []bool, i: int) -> bool {
	if taken[i] {
		return true
	}
	if sets[i].maps[.Color] == "" {
		return false
	}
	for t, j in sets {
		if taken[j] && t.maps[.Color] == sets[i].maps[.Color] {
			return true
		}
	}
	return false
}

// The set a key names best: a listed set (.vmat and the like) over images
// grouped by name; -1 when none or two tie.
@(private = "file")
best_set :: proc(sets: []Texture_Set, key: string, taken: []bool, skip_taken: bool) -> int {
	tokens := set_tokens(key)
	best, best_score, tie := -1, 0, false
	for s, i in sets {
		if skip_taken && set_taken(sets, taken, i) {
			continue
		}
		score := key_match(tokens, s.tokens)
		if score == 0 {
			continue
		}
		score = score * 2 + (s.listed ? 1 : 0)
		if score > best_score {
			best, best_score, tie = i, score, false
		} else if score == best_score {
			tie = true
		}
	}
	return tie ? -1 : best
}

// Matches each need to a set (set -1 for none): by its own name or its
// links' names, then by its meshes' names to a set no other took, then the
// file's name goes to the largest material still without one, and a last
// material and a last set with a colour map are paired.
match_texture_sets :: proc(needs: []Texture_Set_Need, sets: []Texture_Set, file_name: string, allocator := context.allocator) -> []Texture_Set_Match {
	out := make([]Texture_Set_Match, len(needs), allocator)
	taken := make([]bool, len(sets), context.temp_allocator)
	for &o in out {
		o.set = -1
	}
	usable :: proc(s: Texture_Set) -> bool {return s.maps[.Color] != ""}
	for n, i in needs {
		for key in n.keys {
			if b := best_set(sets, key, taken, false); b >= 0 && usable(sets[b]) {
				out[i] = {b, strings.concatenate({"named by '", key, "'"}, allocator)}
				taken[b] = true
				break
			}
		}
	}
	for n, i in needs {
		if out[i].set >= 0 {
			continue
		}
		for key in n.meshes {
			if b := best_set(sets, key, taken, true); b >= 0 && usable(sets[b]) {
				out[i] = {b, strings.concatenate({"named by its mesh '", key, "'"}, allocator)}
				taken[b] = true
				break
			}
		}
	}
	order := make([dynamic]int, context.temp_allocator)
	for n, i in needs {
		if out[i].set < 0 && n.triangles > 0 {
			append(&order, i)
		}
	}
	largest := -1
	for i in order {
		if largest < 0 || needs[i].triangles > needs[largest].triangles {
			largest = i
		}
	}
	if largest >= 0 {
		if b := best_set(sets, file_name, taken, true); b >= 0 && usable(sets[b]) {
			out[largest] = {b, strings.concatenate({"named after the file, for its largest material"}, allocator)}
			taken[b] = true
		}
	}
	left_need, left_needs := -1, 0
	for i in order {
		if out[i].set < 0 {
			left_need = i
			left_needs += 1
		}
	}
	// A set is free only when no taken set shares its colour map, and each
	// colour map counts once.
	left_set, left_sets := -1, 0
	for s, i in sets {
		if !usable(s) || set_taken(sets, taken, i) {
			continue
		}
		already := false
		for k in 0 ..< i {
			already ||= !taken[k] && sets[k].maps[.Color] == s.maps[.Color]
		}
		if !already {
			left_set = i
			left_sets += 1
		}
	}
	if left_needs == 1 && left_sets == 1 {
		out[left_need] = {left_set, strings.clone("the one material and the one texture set left", allocator)}
	}
	return out
}
