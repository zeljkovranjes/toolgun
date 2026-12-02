package usecases

// Bone mapping files of the Toyxyz Blender Retargeter: read onto two rigs,
// and written from toolgun's mappings, so one mapping serves both tools.

import "core:fmt"

import "../domain"
import "../jsondoc"

// A Toyxyz mapping file's source and target sides.
Toyxyz_Mapping :: struct {
	source: domain.Toyxyz_Side,
	target: domain.Toyxyz_Side,
}

// Reads a Toyxyz bone mapping file.
retarget_read_toyxyz :: proc(s: Services, path: string, allocator := context.allocator) -> (mapping: Toyxyz_Mapping, error: string) {
	context.allocator = allocator
	data, ok := s.files.read_file(path, allocator)
	if !ok {
		return {}, fmt.aprintf("cannot read %s", path)
	}
	text := string(data)
	if len(text) >= 3 && text[:3] == "\xEF\xBB\xBF" {
		text = text[3:]
	}
	value, parse_error, parsed := jsondoc.parse(text)
	if !parsed {
		return {}, fmt.aprintf("%s: %s", path, parse_error)
	}
	root, is_object := value.(jsondoc.Object)
	format, _ := jsondoc.get(root, "format")
	if name, is_string := format.(string); !is_object || !is_string || name != domain.TOYXYZ_MAPPING_FORMAT {
		return {}, fmt.aprintf("%s is not a Toyxyz Blender Retargeter bone mapping file", path)
	}
	version, _ := jsondoc.get(root, "version")
	if number, is_number := version.(jsondoc.Number); !is_number || string(number) != fmt.tprint(domain.TOYXYZ_MAPPING_VERSION) {
		return {}, fmt.aprintf("%s: unsupported bone mapping version", path)
	}
	read_side :: proc(root: jsondoc.Object, key: string) -> (side: domain.Toyxyz_Side, ok: bool) {
		entry, _ := jsondoc.get(root, key)
		object := entry.(jsondoc.Object) or_return
		bones_value, _ := jsondoc.get(object, "bones")
		bones := bones_value.(jsondoc.Object) or_return
		side.roles = make([]string, len(bones))
		side.bones = make([]string, len(bones))
		for member, i in bones {
			side.roles[i] = member.key
			side.bones[i] = member.value.(string) or_return
		}
		chain :: proc(object: jsondoc.Object, key: string) -> (names: []string, ok: bool) {
			value, _ := jsondoc.get(object, key)
			array := value.(jsondoc.Array) or_return
			names = make([]string, len(array))
			for item, i in array {
				names[i] = item.(string) or_return
			}
			return names, true
		}
		side.spine = chain(object, "spine") or_return
		side.neck = chain(object, "neck") or_return
		return side, true
	}
	source_ok, target_ok: bool
	mapping.source, source_ok = read_side(root, "source")
	mapping.target, target_ok = read_side(root, "target")
	if !source_ok || !target_ok {
		return {}, fmt.aprintf("%s: a side has an invalid bone list", path)
	}
	return mapping, ""
}

// The text of a Toyxyz bone mapping file for two mapped rigs.
retarget_toyxyz_text :: proc(source: domain.Skeleton, source_mapping: domain.Bone_Mapping, target: domain.Skeleton, target_mapping: domain.Bone_Mapping) -> string {
	context.allocator = context.temp_allocator
	side :: proc(s: domain.Toyxyz_Side) -> jsondoc.Value {
		bones: jsondoc.Object
		for role, i in s.roles {
			jsondoc.set(&bones, role, s.bones[i])
		}
		chain :: proc(names: []string) -> jsondoc.Value {
			array: jsondoc.Array
			for name in names {
				append(&array, name)
			}
			return array
		}
		o: jsondoc.Object
		jsondoc.set(&o, "bones", bones)
		jsondoc.set(&o, "spine", chain(s.spine))
		jsondoc.set(&o, "neck", chain(s.neck))
		return o
	}
	root: jsondoc.Object
	jsondoc.set(&root, "format", string(domain.TOYXYZ_MAPPING_FORMAT))
	jsondoc.set(&root, "version", jsondoc.Number(fmt.tprint(domain.TOYXYZ_MAPPING_VERSION)))
	jsondoc.set(&root, "source", side(domain.toyxyz_side_of(source, source_mapping)))
	jsondoc.set(&root, "target", side(domain.toyxyz_side_of(target, target_mapping)))
	return fmt.tprintf("%s\n", jsondoc.to_string(root))
}

// Writes a Toyxyz bone mapping file for two mapped rigs; never over a file
// that exists.
retarget_write_toyxyz :: proc(s: Services, path: string, source: domain.Skeleton, source_mapping: domain.Bone_Mapping, target: domain.Skeleton, target_mapping: domain.Bone_Mapping) -> (error: string) {
	if s.files.kind(path) != .Missing {
		return fmt.tprintf("%s exists; choose a new file", path)
	}
	text := retarget_toyxyz_text(source, source_mapping, target, target_mapping)
	if !s.files.write_file(path, transmute([]byte)text) {
		return fmt.tprintf("cannot write %s", path)
	}
	return ""
}
