// What a rig export writes and where (Export/ExportRequest.cs,
// VmdlBoneNames.cs): the formats, the checked file name, the files each
// format makes and the per-name _materials folder.
package domain

import "core:path/filepath"
import "core:strings"

Rig_Export_Format :: enum u8 {
	Fbx,
	Vmdl,
	Gltf,
	Glb,
	Obj,
}

Rig_Export_Formats :: bit_set[Rig_Export_Format]

// The library's default: Fbx + Vmdl.
RIG_EXPORT_DEFAULT_FORMATS :: Rig_Export_Formats{.Fbx, .Vmdl}

RIG_EXPORT_FORMAT_NAMES := [Rig_Export_Format]string {
	.Fbx  = "fbx",
	.Vmdl = "vmdl",
	.Gltf = "gltf",
	.Glb  = "glb",
	.Obj  = "obj",
}

// Where the library saved by default, inside a project's Assets.
RIG_EXPORT_FOLDER :: "humanoid_rigger"

Rig_Export_Request :: struct {
	file_name: string,
	directory: string,
	formats:   Rig_Export_Formats,
}

// The request input an export problem concerns.
Rig_Export_Problem :: enum u8 {
	None,
	Formats,
	File_Name,
	// The folder: empty, a file, or (for Vmdl) outside a project's Assets.
	Directory,
}

Rig_Export_Plan :: struct {
	// The name without an extension.
	file_name:          string,
	directory:          string,
	formats:            Rig_Export_Formats,
	// Every file the export writes, in the library's order.
	files:              []string,
	// "<name>_materials" beside them, or "" when the character has no materials.
	material_directory: string,
	// With an error: the input at fault, for showing it beside that field.
	problem:            Rig_Export_Problem,
}

// The files a user opens: not the .bin, .mtl or .dmx beside them.
rig_export_primary_files :: proc(plan: Rig_Export_Plan, allocator := context.allocator) -> []string {
	out := make([dynamic]string, 0, len(plan.files), allocator)
	for f in plan.files {
		switch strings.to_lower(filepath.ext(f), context.temp_allocator) {
		case ".fbx", ".vmdl", ".gltf", ".glb", ".obj":
			append(&out, f)
		}
	}
	return out[:]
}

rig_export_path_for :: proc(plan: Rig_Export_Plan, extension: string, allocator := context.allocator) -> string {
	path, _ := filepath.join({plan.directory, strings.concatenate({plan.file_name, extension}, context.temp_allocator)}, allocator)
	return path
}

// Whether path lies inside the folder root (the same folder included).
rig_export_is_inside :: proc(path, root: string) -> bool {
	if root == "" {
		return false
	}
	relative, err := filepath.rel(root, path, context.temp_allocator)
	if err != nil {
		return false
	}
	return !filepath.is_abs(relative) && relative != ".." && !strings.has_prefix(relative, "../") && !strings.has_prefix(relative, "..\\")
}

@(private = "file")
INVALID_NAME_CHARACTERS :: `<>:"/\|?*`

// ExportRequest.Plan: the checked name and every file the export writes.
// directory may be relative to assets_root, the project's Assets folder ("" when
// the folder is in no project); Vmdl output must be inside it.
rig_export_plan :: proc(request: Rig_Export_Request, assets_root: string, has_materials: bool, allocator := context.allocator) -> (plan: Rig_Export_Plan, error: string) {
	if request.formats == {} {
		return {problem = .Formats}, "Select at least one export format."
	}
	name := strings.trim_space(request.file_name)
	switch strings.to_lower(filepath.ext(name), context.temp_allocator) {
	case ".fbx", ".vmdl", ".gltf", ".glb", ".obj":
		name = name[:len(name) - len(filepath.ext(name))]
	}
	bad := strings.trim_space(name) == "" || name == "." || name == ".." || strings.has_suffix(name, ".") || strings.has_suffix(name, " ") || strings.contains_any(name, INVALID_NAME_CHARACTERS)
	for c in transmute([]byte)name {
		bad ||= c < 32
	}
	if bad {
		return {problem = .File_Name}, "Enter a valid filename without a folder path."
	}
	device := strings.to_upper(strings.split_n(name, ".", 2, context.temp_allocator)[0], context.temp_allocator)
	switch device {
	case "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9":
		return {problem = .File_Name}, "That filename is reserved by Windows."
	}
	if strings.trim_space(request.directory) == "" {
		return {problem = .Directory}, "Choose a destination folder."
	}
	folder := request.directory
	if !filepath.is_abs(folder) && assets_root != "" {
		folder, _ = filepath.join({assets_root, folder}, context.temp_allocator)
	}
	folder, _ = filepath.clean(folder, allocator)
	if .Vmdl in request.formats && !rig_export_is_inside(folder, assets_root) {
		return {problem = .Directory}, "Choose a folder inside an s&box project's Assets folder to save Vmdl files."
	}
	plan.file_name = strings.clone(name, allocator)
	plan.directory = folder
	plan.formats = request.formats
	files := make([dynamic]string, 0, 8, allocator)
	path :: proc(folder, name, extension: string, allocator := context.allocator) -> string {
		joined, _ := filepath.join({folder, strings.concatenate({name, extension}, context.temp_allocator)}, allocator)
		return joined
	}
	if .Fbx in request.formats {
		append(&files, path(folder, name, ".fbx", allocator))
	}
	if .Gltf in request.formats {
		append(&files, path(folder, name, ".gltf", allocator), path(folder, name, ".bin", allocator))
	}
	if .Glb in request.formats {
		append(&files, path(folder, name, ".glb", allocator))
	}
	if .Obj in request.formats {
		append(&files, path(folder, name, ".obj", allocator), path(folder, name, ".mtl", allocator))
	}
	if .Vmdl in request.formats {
		append(&files, path(folder, name, ".dmx", allocator), path(folder, name, ".vmdl", allocator))
	}
	plan.files = files[:]
	if has_materials {
		plan.material_directory = path(folder, name, "_materials", allocator)
	}
	return plan, ""
}

// ExportRequest.Default's name: letters, digits, _ and - kept, the rest _.
rig_export_default_name :: proc(character_name: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for r in character_name {
		if is_letter_or_digit(r) || r == '_' || r == '-' {
			strings.write_rune(&b, r)
		} else {
			strings.write_byte(&b, '_')
		}
	}
	if strings.builder_len(b) == 0 {
		strings.write_string(&b, "character")
	}
	return strings.to_string(b)
}

@(private)
is_letter_or_digit :: proc(r: rune) -> bool {
	return (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r >= 0x80
}

// VmdlBoneNames.Convert: ModelDoc turns namespace colons into underscores.
rig_vmdl_bone_name :: proc(name: string, allocator := context.allocator) -> string {
	if !strings.contains_rune(name, ':') {
		return name
	}
	s, _ := strings.replace_all(name, ":", "_", allocator)
	return s
}

// VmdlBoneNames.Validate: no two bones may become the same s&box name
// (compared without case).
rig_vmdl_bone_names_validate :: proc(bones: []Rig_Bone) -> string {
	seen := make(map[string]string, len(bones), context.temp_allocator)
	for b in bones {
		converted := strings.to_lower(rig_vmdl_bone_name(b.name, context.temp_allocator), context.temp_allocator)
		if previous, ok := seen[converted]; ok {
			return strings.concatenate({"Bone names '", previous, "' and '", b.name, "' both become '", rig_vmdl_bone_name(b.name, context.temp_allocator), "' in s&box. Rename one bone in the profile."})
		}
		seen[converted] = b.name
	}
	return ""
}
