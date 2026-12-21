package usecases

import "core:crypto"
import "core:fmt"
import "core:path/filepath"
import "core:strings"

import "../domain"
import ac "../domain/assetcheck"

// SlangMaterialCompiler locates shader sources beside the material or in
// active editor projects. A headless worker mounts the texture paths, but
// has no active projects. Give cross-mount materials and their shader a
// common temporary root; never install library sources in the user's Assets.
@(private)
compile_library_materials :: proc(s: Services, worker: []string, wine: bool, engine, project: string, settings: domain.Project_Settings, roots: []ac.Root, files: []string, progress: ^Progress) -> (remaining: []string, done: []Compile_Outcome, error: string) {
	remaining = files
	library := false
	for r in roots {
		if r.kind == .Library && s.files.kind(join({r.folder, "shaders"}, context.temp_allocator)) == .Directory {
			library = true
			break
		}
	}
	if !library {
		return
	}
	refs :: proc(s: Services, file: string, ext: string, format: ac.Text_Format) -> []ac.Raw_Ref {
		data, ok := s.files.read_file(file, context.temp_allocator)
		if !ok {
			return nil
		}
		facts: ac.File_Facts
		ac.read_text_facts(string(data), ac.text_format_of(string(data), format), ext, nil, &facts, context.temp_allocator)
		return facts.refs
	}
	materials := make(map[string]bool, context.temp_allocator)
	for file in files {
		switch strings.to_lower(filepath.ext(file), context.temp_allocator) {
		case ".vmat":
			materials[forward(file)] = true
		case ".vmdl":
			for ref in refs(s, file, "vmdl", .Kv3) {
				path, key := ac.normalize_reference(ref.text)
				if !strings.has_suffix(key, ".vmat") || strings.contains_any(path, ":\r\n") || strings.contains(path, "../") {
					continue
				}
				for root in roots {
					candidate := join({root.folder, path}, context.temp_allocator)
					if s.files.kind(candidate) == .File {
						materials[forward(candidate)] = true
						break
					}
				}
			}
		}
	}
	if len(materials) == 0 {
		return
	}
	completed := make(map[string]bool, context.temp_allocator)
	for r in roots {
		if r.kind != .Project && r.kind != .Library {
			continue
		}
		prefix := strings.concatenate({r.folder, "/"}, context.temp_allocator)
		copies := make(map[string]string, context.temp_allocator)
		for file in materials {
			if !strings.has_prefix(file, prefix) {
				continue
			}
			for ref in refs(s, file, "vmat", .Kv1) {
				if !strings.equal_fold(ref.key, "shader") {
					continue
				}
				path, key := ac.normalize_reference(ref.text)
				if !strings.has_suffix(key, ".shader") || strings.contains_any(path, ":\r\n") || strings.contains(path, "../") || s.files.kind(join({r.folder, path}, context.temp_allocator)) == .File {
					continue
				}
				for lib in roots {
					if lib.kind != .Library {
						continue
					}
					shader := join({lib.folder, path}, context.temp_allocator)
					if s.files.kind(shader) == .File {
						copies[path] = shader
						copies[file[len(prefix):]] = file
						break
					}
				}
			}
		}
		if len(copies) == 0 {
			continue
		}
		id: [8]byte
		crypto.rand_bytes(id[:])
		stage := join({project, ".toolgun", fmt.tprintf("materials-%x", transmute(u64)id)}, context.temp_allocator)
		if s.files.kind(stage) != .Missing || !s.files.make_directory(stage) {
			return nil, nil, fmt.aprintf("Cannot create temporary material folder %s", stage)
		}
		defer s.files.remove_tree(stage)
		mounts := make([]ac.Root, 1 + len(roots), context.temp_allocator)
		mounts[0] = {.Library, "toolgun", forward(stage)}
		copy(mounts[1:], roots)
		for path, from in copies {
			to := join({stage, path}, context.temp_allocator)
			if !journal_path_ok(s, stage, to) || !s.files.make_directory(filepath.dir(to)) || !s.files.copy_file(from, to) {
				return nil, nil, fmt.aprintf("Cannot stage %s for material compilation", from)
			}
		}
		// Two materials can generate the very same texture.
		for path, from in copies {
			if !materials[from] {
				continue
			}
			staged := join({stage, path}, context.temp_allocator)
			out := compile_with_worker(s, worker, wine, engine, settings, mounts, {staged}, 1, progress)[0]
			if !out.result.ok {
				return nil, nil, fmt.aprintf("%s: %s", from, out.result.message)
			}
			completed[from] = true
		}
		for output in compiled_files(s, stage) {
			relative := output[len(stage)+1:]
			to := join({r.folder, relative}, context.temp_allocator)
			if !journal_path_ok(s, r.folder, to) || !s.files.make_directory(filepath.dir(to)) || !s.files.rename(output, to) {
				return nil, nil, fmt.aprintf("Cannot install compiled material output %s", to)
			}
		}
	}
	if len(completed) > 0 {
		pending := make([dynamic]string, context.temp_allocator)
		results := make([dynamic]Compile_Outcome)
		for file in files {
			if completed[forward(file)] {
				append(&results, Compile_Outcome{file = file, result = {compiler = "contentworker", ok = true}})
			} else {
				append(&pending, file)
			}
		}
		remaining, done = pending[:], results[:]
	}
	return
}
