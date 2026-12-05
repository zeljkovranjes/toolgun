// What every importer shares: the asset browser's catalog (what a source
// holds, its kinds, sizes and folders, filtered and sorted the same way on
// every screen), and the s&box prefabs and scenes an import writes. A
// source's own rules (Unity, Unreal, Godot...) live in their own packages
// and fill these.
package importer

import "core:slice"
import "core:strings"

Asset_Kind :: enum u8 {
	Model,
	Prefab,
	Scene,
	Material,
	Texture,
	Animation,
	Audio,
	Other,
}

ASSET_KIND_NAMES := [Asset_Kind]string {
	.Model     = "model",
	.Prefab    = "prefab",
	.Scene     = "scene",
	.Material  = "material",
	.Texture   = "texture",
	.Animation = "animation",
	.Audio     = "audio",
	.Other     = "other",
}

// The kinds an import converts; the rest are listed but not taken.
IMPORTABLE_KINDS :: bit_set[Asset_Kind]{.Model, .Prefab, .Scene, .Material, .Texture, .Animation}

Asset :: struct {
	// The source's own id (a Unity guid); unique in the catalog.
	id:        string,
	name:      string,
	// Where it sits in the source, forward slashes ("Assets/Characters/Ethan.fbx").
	path:      string,
	// path's folder ("" at the top).
	folder:    string,
	kind:      Asset_Kind,
	// The file's format in a word (FBX, PNG, Prefab).
	format:    string,
	// Bytes on disk.
	size:      i64,
	// Triangles of a model; -1 until measured.
	triangles: int,
	// A texture's size in pixels; 0 until read.
	width:     int,
	height:    int,
	// Frames of an animation; 0 when unknown.
	frames:    int,
	// The file itself, absolute.
	file:      string,
	// An image the source made for it (a .unitypackage's preview.png), "" for none.
	preview:   string,
}

Catalog :: struct {
	// What was opened (a package, a folder, a game) and the folder its
	// files are read from.
	source:  string,
	root:    string,
	// A word for what the source is ("Unity package", "Unity project").
	kind:    string,
	assets:  [dynamic]Asset,
	// Every folder holding an asset, sorted; a folder's parents are listed too.
	folders: []string,
	counts:  [Asset_Kind]int,
	notes:   [dynamic]string,
}

Sort_Key :: enum u8 {
	Name,
	Kind,
	Triangles,
	Size,
	Path,
}

SORT_KEY_NAMES := [Sort_Key]string {
	.Name      = "name",
	.Kind      = "type",
	.Triangles = "tris",
	.Size      = "size",
	.Path      = "path",
}

Filter :: struct {
	// Kinds shown; empty shows every kind.
	kinds:      bit_set[Asset_Kind],
	// A substring of the name or path, without regard to case.
	search:     string,
	// Only assets in this folder or under it ("" for all).
	folder:     string,
	sort:       Sort_Key,
	descending: bool,
}

// Fills the folders and counts once the assets are in.
catalog_finish :: proc(c: ^Catalog, allocator := context.allocator) {
	seen := make(map[string]bool, 64, context.temp_allocator)
	folders := make([dynamic]string, allocator)
	c.counts = {}
	for a in c.assets {
		c.counts[a.kind] += 1
		f := a.folder
		for f != "" && !seen[f] {
			seen[f] = true
			append(&folders, f)
			slash := strings.last_index_byte(f, '/')
			f = slash >= 0 ? f[:slash] : ""
		}
	}
	slice.sort(folders[:])
	c.folders = folders[:]
}

// The indices of the assets a filter shows, in its order.
filter_assets :: proc(c: ^Catalog, f: Filter, allocator := context.allocator) -> []int {
	out := make([dynamic]int, 0, len(c.assets), allocator)
	needle := strings.to_lower(strings.trim_space(f.search), context.temp_allocator)
	for a, i in c.assets {
		if f.kinds != {} && a.kind not_in f.kinds {
			continue
		}
		if f.folder != "" && !(a.folder == f.folder || strings.has_prefix(a.folder, f.folder) && len(a.folder) > len(f.folder) && a.folder[len(f.folder)] == '/') {
			continue
		}
		if needle != "" && !contains_fold(a.name, needle) && !contains_fold(a.path, needle) {
			continue
		}
		append(&out, i)
	}
	Ctx :: struct {
		c: ^Catalog,
		f: Filter,
	}
	ctx := Ctx{c, f}
	context.user_ptr = &ctx
	slice.stable_sort_by(out[:], proc(a, b: int) -> bool {
		ctx := (^Ctx)(context.user_ptr)
		x, y := ctx.c.assets[a], ctx.c.assets[b]
		if ctx.f.descending {
			x, y = y, x
		}
		switch ctx.f.sort {
		case .Kind:
			if x.kind != y.kind {
				return x.kind < y.kind
			}
		case .Triangles:
			if x.triangles != y.triangles {
				return x.triangles < y.triangles
			}
		case .Size:
			if x.size != y.size {
				return x.size < y.size
			}
		case .Path:
			return less_fold(x.path, y.path)
		case .Name:
		}
		if !strings.equal_fold(x.name, y.name) {
			return less_fold(x.name, y.name)
		}
		return less_fold(x.path, y.path)
	})
	return out[:]
}

// The asset with an id, or -1.
find_asset :: proc(c: ^Catalog, id: string) -> int {
	for a, i in c.assets {
		if a.id == id {
			return i
		}
	}
	return -1
}

// "12.4 MB", "830 KB", "512 B".
size_text :: proc(bytes: i64, buffer: []byte) -> string {
	b := strings.builder_from_bytes(buffer)
	switch {
	case bytes >= 1 << 30:
		write_fixed(&b, f64(bytes) / f64(1 << 30))
		strings.write_string(&b, " GB")
	case bytes >= 1 << 20:
		write_fixed(&b, f64(bytes) / f64(1 << 20))
		strings.write_string(&b, " MB")
	case bytes >= 1 << 10:
		strings.write_i64(&b, (bytes + 512) >> 10)
		strings.write_string(&b, " KB")
	case:
		strings.write_i64(&b, bytes)
		strings.write_string(&b, " B")
	}
	return strings.to_string(b)
}

@(private = "file")
write_fixed :: proc(b: ^strings.Builder, v: f64) {
	tenths := i64(v * 10 + 0.5)
	strings.write_i64(b, tenths / 10)
	strings.write_byte(b, '.')
	strings.write_i64(b, tenths % 10)
}

// ASCII case-insensitive substring test; needle is lower case.
contains_fold :: proc(s, needle: string) -> bool {
	if len(needle) == 0 {
		return true
	}
	outer: for i := 0; i + len(needle) <= len(s); i += 1 {
		for j in 0 ..< len(needle) {
			c := s[i + j]
			if c >= 'A' && c <= 'Z' {
				c += 'a' - 'A'
			}
			if c != needle[j] {
				continue outer
			}
		}
		return true
	}
	return false
}

@(private = "file")
less_fold :: proc(a, b: string) -> bool {
	for i in 0 ..< min(len(a), len(b)) {
		x, y := a[i], b[i]
		if x >= 'A' && x <= 'Z' {
			x += 'a' - 'A'
		}
		if y >= 'A' && y <= 'Z' {
			y += 'a' - 'A'
		}
		if x != y {
			return x < y
		}
	}
	return len(a) < len(b)
}
