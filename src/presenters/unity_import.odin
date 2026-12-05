package presenters

import "core:fmt"
import "core:strings"

import "../domain/importer"
import "../jsondoc"
import "../usecases"

// The asset browser's rows, the same in the CLI's list and the GUI.
importer_rows :: proc(c: ^importer.Catalog, shown: []int) -> [][]string {
	rows := make([dynamic][]string, context.temp_allocator)
	append(&rows, row("Type", "Name", "Tris", "Size", "Path"))
	for i in shown {
		a := c.assets[i]
		append(&rows, row(importer_kind_word(a), a.name, triangles_text(a.triangles), size_cell(a.size), a.path))
	}
	return rows[:]
}

// "model (FBX)", "texture (PNG)".
importer_kind_word :: proc(a: importer.Asset) -> string {
	return fmt.tprintf("%s (%s)", importer.ASSET_KIND_NAMES[a.kind], a.format)
}

triangles_text :: proc(t: int) -> string {
	if t < 0 {
		return ""
	}
	return fmt.tprintf("%d", t)
}

size_cell :: proc(bytes: i64) -> string {
	buffer := make([]byte, 32, context.temp_allocator)
	return importer.size_text(bytes, buffer)
}

// "Standard Assets: 1204 assets (55 models, 106 prefabs, 13 scenes, ...)".
importer_counts :: proc(c: ^importer.Catalog) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%s", plural(len(c.assets), "asset", "assets"))
	first := true
	for kind in importer.Asset_Kind {
		if c.counts[kind] == 0 {
			continue
		}
		strings.write_string(&b, first ? " (" : ", ")
		first = false
		fmt.sbprintf(&b, "%d %s", c.counts[kind], importer.ASSET_KIND_NAMES[kind])
		if c.counts[kind] != 1 {
			strings.write_byte(&b, 's')
		}
	}
	if !first {
		strings.write_byte(&b, ')')
	}
	return strings.to_string(b)
}

// The import's summary rows: what was written and where.
unity_result_rows :: proc(r: ^usecases.Unity_Import_Result) -> [][]string {
	rows := make([dynamic][]string, context.temp_allocator)
	append(&rows, row("Models", fmt.tprint(r.models)))
	append(&rows, row("Prefabs", fmt.tprint(r.prefabs)))
	append(&rows, row("Scenes", fmt.tprint(r.scenes)))
	append(&rows, row("Materials", fmt.tprint(r.materials)))
	append(&rows, row("Textures", fmt.tprint(r.textures)))
	append(&rows, row("Animations", fmt.tprint(r.animations)))
	append(&rows, row("LOD groups", fmt.tprint(r.lod_groups)))
	append(&rows, row("Colliders", fmt.tprint(r.colliders)))
	append(&rows, row("Lights", fmt.tprint(r.lights)))
	append(&rows, row("Terrains", fmt.tprint(r.terrains)))
	if len(r.presets) > 0 {
		append(&rows, row("Presets", strings.join(r.presets[:], ", ", context.temp_allocator)))
	}
	append(&rows, row("Folder", r.folder))
	if r.report != "" {
		append(&rows, row("Report", r.report))
	}
	return rows[:]
}

// What was left out, counted by component: "MonoBehaviour ThirdPersonCharacter: 2".
unity_unsupported_rows :: proc(r: ^usecases.Unity_Import_Result) -> [][]string {
	counts := make(map[string]int, 16, context.temp_allocator)
	order := make([dynamic]string, context.temp_allocator)
	for u in r.unsupported {
		if u.component not_in counts {
			append(&order, u.component)
		}
		counts[u.component] += 1
	}
	rows := make([dynamic][]string, context.temp_allocator)
	for name in order {
		append(&rows, row(name, fmt.tprint(counts[name])))
	}
	return rows[:]
}

importer_json :: proc(c: ^importer.Catalog, shown: []int) -> string {
	doc := make(jsondoc.Object, context.temp_allocator)
	jsondoc.set(&doc, "source", c.source)
	jsondoc.set(&doc, "kind", c.kind)
	list := make(jsondoc.Array, context.temp_allocator)
	for i in shown {
		a := c.assets[i]
		o := make(jsondoc.Object, context.temp_allocator)
		jsondoc.set(&o, "id", a.id)
		jsondoc.set(&o, "name", a.name)
		jsondoc.set(&o, "type", importer.ASSET_KIND_NAMES[a.kind])
		jsondoc.set(&o, "format", a.format)
		jsondoc.set(&o, "path", a.path)
		jsondoc.set(&o, "size", jsondoc.Number(fmt.tprint(a.size)))
		if a.triangles >= 0 {
			jsondoc.set(&o, "triangles", jsondoc.Number(fmt.tprint(a.triangles)))
		}
		append(&list, o)
	}
	jsondoc.set(&doc, "assets", list)
	return jsondoc.to_string(doc, context.temp_allocator)
}

// Words for the --kind filter: model, prefab, scene, material, texture, animation, audio, other.
parse_asset_kinds :: proc(text: string) -> (kinds: bit_set[importer.Asset_Kind], ok: bool) {
	for word in strings.split(text, ",", context.temp_allocator) {
		w := strings.to_lower(strings.trim_space(word), context.temp_allocator)
		w = strings.trim_suffix(w, "s")
		found := false
		for name, kind in importer.ASSET_KIND_NAMES {
			if name == w {
				kinds += {kind}
				found = true
			}
		}
		if !found {
			return {}, false
		}
	}
	return kinds, true
}

parse_sort_key :: proc(text: string) -> (key: importer.Sort_Key, ok: bool) {
	for name, k in importer.SORT_KEY_NAMES {
		if name == text {
			return k, true
		}
	}
	return {}, false
}

// The `toolgun import unity` command an import is: the source, the
// filter's flags when every asset it shows is chosen, else --only with the
// chosen ids, and the options.
unity_import_command :: proc(source: string, ids: []string, filter: importer.Filter, all_shown: bool, request: usecases.Unity_Import_Request) -> string {
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "import", "unity", source != "" ? source : "SOURCE")
	if all_shown {
		if filter.kinds != {} {
			words := make([dynamic]string, context.temp_allocator)
			for kind in filter.kinds {
				append(&words, importer.ASSET_KIND_NAMES[kind])
			}
			append(&args, "--kind", strings.join(words[:], ",", context.temp_allocator))
		}
		if filter.search != "" {
			append(&args, "--search", filter.search)
		}
		if filter.folder != "" {
			append(&args, "--folder", filter.folder)
		}
	} else if len(ids) > 0 {
		append(&args, "--only", strings.join(ids, ",", context.temp_allocator))
	}
	append(&args, "--to", request.to != "" ? request.to : "PROJECT")
	if !request.presets {
		append(&args, "--no-presets")
	}
	return toolgun_command(..args[:])
}
