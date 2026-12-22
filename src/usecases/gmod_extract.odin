package usecases

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../domain"
import "../formats/gma"

Gmod_Extract_Result :: struct {
	files:       int,
	models:      int,
	converted:   int,
	directory:   string,
	warnings:    string,
	model_paths: []string,
}

@(private = "file")
Gmod_Extract_Entry :: struct {
	entry:      gma.Entry,
	parts:      []string,
	lower_path: string,
}

@(private = "file")
Gmod_Extracted_Model :: struct {
	rel_path:   string,
	lower_path: string,
	abs_path:   string,
}

@(private = "file")
Gmod_Raw_Extract :: struct {
	files:       int,
	directory:   string,
	model_paths: []string,
	models:      []Gmod_Extracted_Model,
	incomplete:  []string,
}

gmod_extract :: proc(s: Services, source, destination: string, formats: domain.Rig_Export_Formats, engine_path: string) -> (result: Gmod_Extract_Result, error: string) {
	owner := context.allocator
	prev_temp := context.temp_allocator
	defer {
		context.allocator = owner
		context.temp_allocator = prev_temp
	}

	meta_arena: virtual.Arena
	if virtual.arena_init_growing(&meta_arena) != nil {
		return {}, "Not enough memory to extract the addon."
	}
	defer virtual.arena_destroy(&meta_arena)
	meta_alloc := virtual.arena_allocator(&meta_arena)

	raw, raw_err := gmod_extract_raw(s, source, destination, formats, engine_path, owner, meta_alloc)
	if raw_err != "" {
		return {}, raw_err
	}

	result.files = raw.files
	result.directory = raw.directory
	result.models = len(raw.models)
	result.model_paths = raw.model_paths

	if formats == {} {
		return result, ""
	}

	context.allocator = meta_alloc
	context.temp_allocator = meta_alloc

	fail_notes := make([dynamic]string, meta_alloc)
	warn_notes := make([dynamic]string, meta_alloc)
	for rel in raw.incomplete {
		append(&fail_notes, fmt.aprintf("- %s: missing matching .vvd or .vtx companion file", rel, allocator = meta_alloc))
	}

	if len(raw.models) == 0 {
		if len(fail_notes) > 0 {
			wb := strings.builder_make(owner)
			strings.write_string(&wb, "No convertible .mdl models with matching .vvd and .vtx files were found:")
			for note in fail_notes {
				strings.write_byte(&wb, '\n')
				strings.write_string(&wb, note)
			}
			result.warnings = strings.to_string(wb)
		} else {
			result.warnings = strings.clone("No convertible .mdl models with matching .vvd and .vtx files were found in this addon.", owner)
		}
		return result, ""
	}

	used_names := make(map[string]struct{}, max(len(raw.models), 8), meta_alloc)
	failed_count := 0

	for m in raw.models {
		stem := filepath.stem(m.rel_path)
		base_name := strings.to_lower(domain.rig_export_default_name(stem, meta_alloc), meta_alloc)
		if gmod_is_windows_reserved(base_name) {
			base_name = strings.concatenate({base_name, "_model"}, meta_alloc)
		}
		unique_name := base_name
		for n := 2; (unique_name in used_names); n += 1 {
			unique_name = fmt.aprintf("%s_%d", base_name, n, allocator = meta_alloc)
		}
		used_names[unique_name] = {}

		conv_dir := join({result.directory, "converted", unique_name}, meta_alloc)

		model_arena: virtual.Arena
		if virtual.arena_init_growing(&model_arena) != nil {
			failed_count += 1
			append(&fail_notes, fmt.aprintf("- %s: out of memory", m.rel_path, allocator = meta_alloc))
			continue
		}

		model_warnings := make([dynamic]string, meta_alloc)
		context.allocator = virtual.arena_allocator(&model_arena)
		context.temp_allocator = context.allocator
		conv_err := gmod_convert_model(s, m.abs_path, conv_dir, unique_name, formats, engine_path, &model_warnings)
		if conv_err != "" {
			failed_count += 1
			append(&fail_notes, fmt.aprintf("- %s: %s", m.rel_path, conv_err, allocator = meta_alloc))
		} else {
			result.converted += 1
			for w in model_warnings {
				if w != "" {
					append(&warn_notes, fmt.aprintf("- %s: %s", m.rel_path, w, allocator = meta_alloc))
				}
			}
		}
		context.allocator = meta_alloc
		context.temp_allocator = meta_alloc
		virtual.arena_destroy(&model_arena)
	}

	if failed_count > 0 || len(fail_notes) > 0 || len(warn_notes) > 0 {
		wb := strings.builder_make(owner)
		if failed_count > 0 {
			fmt.sbprintf(&wb, "%d of %d models failed to convert:", failed_count, len(raw.models))
			for note in fail_notes {
				strings.write_byte(&wb, '\n')
				strings.write_string(&wb, note)
			}
		} else if len(fail_notes) > 0 {
			strings.write_string(&wb, "Some models could not be converted:")
			for note in fail_notes {
				strings.write_byte(&wb, '\n')
				strings.write_string(&wb, note)
			}
		}
		if len(warn_notes) > 0 {
			if strings.builder_len(wb) > 0 {
				strings.write_byte(&wb, '\n')
			}
			strings.write_string(&wb, "Conversion warnings:")
			for note in warn_notes {
				strings.write_byte(&wb, '\n')
				strings.write_string(&wb, note)
			}
		}
		result.warnings = strings.to_string(wb)
	}

	return result, ""
}

@(private = "file")
gmod_extract_raw :: proc(s: Services, source, destination: string, formats: domain.Rig_Export_Formats, engine_path: string, owner, meta_alloc: runtime.Allocator) -> (raw: Gmod_Raw_Extract, error: string) {
	work: virtual.Arena
	if virtual.arena_init_growing(&work) != nil {
		return {}, strings.clone("Not enough memory to read the addon.", owner)
	}
	defer virtual.arena_destroy(&work)
	context.allocator = virtual.arena_allocator(&work)
	context.temp_allocator = context.allocator
	defer if error != "" {
		error = strings.clone(error, owner)
	}

	if strings.trim_space(source) == "" || !strings.equal_fold(filepath.ext(source), ".gma") {
		return {}, "Choose an uncompressed Garry's Mod .gma file."
	}
	if s.files.kind(source) != .File {
		return {}, fmt.aprintf("Cannot read %s.", source)
	}
	if formats - {.Fbx, .Glb, .Vmdl} != {} {
		return {}, "Garry's Mod extraction supports FBX, GLB, and VMDL conversion formats only."
	}
	if strings.trim_space(destination) == "" {
		return {}, "Choose an existing destination folder."
	}

	dest_abs := s.files.absolute_path(destination, context.allocator)
	if s.files.kind(dest_abs) != .Directory {
		return {}, fmt.aprintf("Destination '%s' is not an existing folder.", destination)
	}

	stem := filepath.stem(source)
	safe_stem := strings.to_lower(domain.rig_export_default_name(stem, context.allocator), context.allocator)
	extract_name := strings.concatenate({safe_stem, "_extracted"})
	extract_dir := join({dest_abs, extract_name})

	if .Vmdl in formats {
		assets := rig_export_assets_root(s, dest_abs, context.temp_allocator)
		if !domain.rig_export_is_inside(extract_dir, assets) {
			return {}, "Choose a destination inside an s&box project's Assets folder to save VMDL files."
		}
		if reason := protected(s, extract_dir, engine_path); reason != "" {
			return {}, reason
		}
	}

	if _, exists := s.files.stat(extract_dir, context.temp_allocator); exists {
		return {}, fmt.aprintf("'%s' already exists. Choose another destination or remove the existing folder.", extract_dir)
	}

	entries, problem := gmod_files(s, source)
	if problem != "" {
		return {}, problem
	}

	planned := make([dynamic]Gmod_Extract_Entry, 0, len(entries))
	seen_files := make(map[string]struct{}, max(len(entries), 8))
	seen_dirs := make(map[string]struct{}, max(len(entries), 8))

	for entry in entries {
		if !gmod_is_extractable_asset(entry.path) {
			continue
		}
		parts, lower_path, unsafe := gmod_safe_archive_path(entry.path)
		if unsafe != "" {
			return {}, unsafe
		}
		if lower_path in seen_files || lower_path in seen_dirs {
			return {}, fmt.aprintf("Duplicate or conflicting path '%s' in addon.", entry.path)
		}
		dir_builder := strings.builder_make(context.temp_allocator)
		for seg, idx in parts[:len(parts) - 1] {
			if idx > 0 {
				strings.write_byte(&dir_builder, '/')
			}
			strings.write_string(&dir_builder, strings.to_lower(seg, context.temp_allocator))
			dir_key := strings.to_string(dir_builder)
			if dir_key in seen_files {
				return {}, fmt.aprintf("Conflicting file and folder path '%s' in addon.", entry.path)
			}
			seen_dirs[strings.clone(dir_key)] = {}
		}
		seen_files[lower_path] = {}
		append(&planned, Gmod_Extract_Entry{entry = entry, parts = parts, lower_path = lower_path})
	}

	if len(planned) == 0 {
		return {}, "No extractable models or materials were found in this addon."
	}

	slice.sort_by(planned[:], proc(a, b: Gmod_Extract_Entry) -> bool {
		return a.lower_path < b.lower_path
	})

	if !s.files.make_new_directory(extract_dir) {
		return {}, fmt.aprintf("Cannot create '%s'. Choose another destination or ensure it is writable.", extract_dir)
	}

	raw_ok := false
	defer if !raw_ok {
		_ = s.files.remove_all(extract_dir)
	}

	created_dirs := make(map[string]string, 32)
	extracted_abs := make(map[string]string, len(planned))
	mdl_entries := make([dynamic]Gmod_Extracted_Model)

	for item in planned {
		cur_dir := extract_dir
		dir_builder := strings.builder_make(context.temp_allocator)
		for seg, idx in item.parts[:len(item.parts) - 1] {
			if idx > 0 {
				strings.write_byte(&dir_builder, '/')
			}
			strings.write_string(&dir_builder, strings.to_lower(seg, context.temp_allocator))
			dir_key := strings.to_string(dir_builder)
			if existing, known := created_dirs[dir_key]; known {
				cur_dir = existing
			} else {
				next_dir := join({cur_dir, seg})
				if !s.files.make_new_directory(next_dir) {
					return {}, fmt.aprintf("Cannot create folder '%s'.", next_dir)
				}
				created_dirs[strings.clone(dir_key)] = next_dir
				cur_dir = next_dir
			}
		}

		file_name := item.parts[len(item.parts) - 1]
		file_abs := join({cur_dir, file_name})
		if !s.files.write_new_file(file_abs, item.entry.data) {
			return {}, fmt.aprintf("Cannot write extracted file '%s'.", file_abs)
		}

		raw.files += 1
		extracted_abs[item.lower_path] = file_abs
		if strings.has_suffix(item.lower_path, ".mdl") {
			append(&mdl_entries, Gmod_Extracted_Model{
				rel_path   = item.entry.path,
				lower_path = item.lower_path,
				abs_path   = file_abs,
			})
		}
	}

	applicable := make([dynamic]Gmod_Extracted_Model, 0, len(mdl_entries), meta_alloc)
	incomplete := make([dynamic]string, meta_alloc)

	for m in mdl_entries {
		lower_stem := m.lower_path[:len(m.lower_path) - 4]
		has_vvd := strings.concatenate({lower_stem, ".vvd"}) in extracted_abs
		has_vtx := (strings.concatenate({lower_stem, ".dx90.vtx"}) in extracted_abs) ||
		           (strings.concatenate({lower_stem, ".vtx"}) in extracted_abs) ||
		           (strings.concatenate({lower_stem, ".dx80.vtx"}) in extracted_abs)
		if has_vvd && has_vtx {
			append(&applicable, Gmod_Extracted_Model{
				rel_path   = strings.clone(m.rel_path, meta_alloc),
				lower_path = strings.clone(m.lower_path, meta_alloc),
				abs_path   = strings.clone(m.abs_path, owner),
			})
		} else if has_vvd || has_vtx {
			append(&incomplete, strings.clone(m.rel_path, meta_alloc))
		}
	}

	model_paths := make([]string, len(applicable), owner)
	for m, i in applicable {
		model_paths[i] = m.abs_path
	}

	raw.directory = strings.clone(extract_dir, owner)
	raw.model_paths = model_paths
	raw.models = applicable[:]
	raw.incomplete = incomplete[:]
	raw_ok = true
	return raw, ""
}

@(private = "file")
gmod_is_extractable_asset :: proc(path: string) -> bool {
	if len(path) == 0 {
		return false
	}
	base := filepath.base(path)
	dot := strings.index_byte(base, '.')
	if dot <= 0 {
		return false
	}
	ext := strings.to_lower(filepath.ext(base), context.temp_allocator)
	if len(path) > 7 && strings.equal_fold(path[:7], "models/") {
		switch ext {
		case ".mdl", ".vvd", ".vtx", ".ani", ".phy", ".vta", ".smd", ".dmx":
			return true
		}
		return false
	}
	if len(path) > 10 && strings.equal_fold(path[:10], "materials/") {
		switch ext {
		case ".vmt", ".vtf", ".png", ".jpg", ".jpeg", ".tga", ".bmp", ".webp", ".psd", ".tif", ".tiff", ".dds", ".exr", ".hdr", ".ktx2", ".gif", ".qoi":
			return true
		}
		return false
	}
	return false
}

@(private = "file")
gmod_safe_archive_path :: proc(path: string) -> (parts: []string, lower_path: string, error: string) {
	if len(path) == 0 || len(path) > 512 || strings.has_prefix(path, "/") || strings.has_suffix(path, "/") {
		return nil, "", fmt.aprintf("Unsafe entry path '%s' in addon.", path)
	}
	for b in transmute([]byte)path {
		if b < 0x20 || b == 0x7f || b == '\\' || b == ':' {
			return nil, "", fmt.aprintf("Unsafe entry path '%s' in addon.", path)
		}
	}
	segs := strings.split(path, "/")
	for seg in segs {
		if len(seg) == 0 || seg == "." || seg == ".." || strings.has_suffix(seg, ".") || strings.has_suffix(seg, " ") {
			return nil, "", fmt.aprintf("Unsafe entry path '%s' in addon.", path)
		}
		if strings.contains_any(seg, `<>:"/\|?*`) {
			return nil, "", fmt.aprintf("Unsafe entry path '%s' in addon.", path)
		}
		device := strings.split_n(seg, ".", 2, context.temp_allocator)[0]
		if gmod_is_windows_reserved(device) {
			return nil, "", fmt.aprintf("Unsafe Windows reserved name '%s' in addon path '%s'.", seg, path)
		}
	}
	return segs, strings.to_lower(path), ""
}

@(private = "file")
gmod_is_windows_reserved :: proc(name: string) -> bool {
	upper := strings.to_upper(strings.trim_right(name, ". "), context.temp_allocator)
	switch upper {
	case "CON", "PRN", "AUX", "NUL",
	     "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
	     "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9":
		return true
	}
	return false
}
