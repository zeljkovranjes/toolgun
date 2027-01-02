package presenters

import "core:fmt"
import "core:strings"

import "../domain"
import "../jsondoc"
import "../usecases"

// The file converter in the words the CLI and the window share.

@(private = "file")
counted :: proc(parts: ^[dynamic]string, n: int, one, many: string) {
	if n > 0 {
		append(parts, fmt.tprintf("%d %s", n, n == 1 ? one : many))
	}
}

@(private = "file")
contents :: proc(bones, meshes, triangles, materials, morphs, clips, frames: int) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	counted(&parts, bones, "bone", "bones")
	if meshes > 0 {
		append(&parts, fmt.tprintf("%d %s of %d triangles", meshes, meshes == 1 ? "mesh" : "meshes", triangles))
	}
	counted(&parts, materials, "material", "materials")
	counted(&parts, morphs, "morph", "morphs")
	if clips > 0 {
		append(&parts, fmt.tprintf("%d %s of %d frames", clips, clips == 1 ? "clip" : "clips", frames))
	}
	return strings.join(parts[:], ", ", context.temp_allocator)
}

convert_contents :: proc(session: ^usecases.Conversion) -> string {
	triangles, morphs, frames := 0, 0, 0
	for m in session.source.meshes {
		triangles += len(m.indices) / 3
		morphs += len(m.morphs)
	}
	for c in session.clips {
		frames += c.frames
	}
	return contents(len(session.source.skeleton.bones), len(session.source.meshes), triangles, len(session.materials), morphs, len(session.clips), frames)
}

convert_result :: proc(w: usecases.Conversion_Written) -> string {
	return fmt.tprintf("%s with %s", domain.CONVERT_NAMES[w.format], contents(w.bones, w.meshes, w.triangles, w.materials, w.morphs, w.clips, w.frames))
}

convert_json :: proc(session: ^usecases.Conversion, w: usecases.Conversion_Written, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	list :: proc(items: []string) -> jsondoc.Array {
		out := make(jsondoc.Array)
		for i in items {
			append(&out, i)
		}
		return out
	}
	number :: proc(v: int) -> jsondoc.Value {return jsondoc.Number(fmt.aprintf("%d", v))}
	o := make(jsondoc.Object)
	jsondoc.set(&o, "source", session.source.path)
	jsondoc.set(&o, "kind", session.kind)
	if session.source.companion != "" {
		jsondoc.set(&o, "model", session.source.companion)
	}
	jsondoc.set(&o, "format", domain.CONVERT_NAMES[w.format])
	jsondoc.set(&o, "written", w.written)
	jsondoc.set(&o, "files", list(w.files))
	jsondoc.set(&o, "bones", number(w.bones))
	jsondoc.set(&o, "meshes", number(w.meshes))
	jsondoc.set(&o, "triangles", number(w.triangles))
	jsondoc.set(&o, "materials", number(w.materials))
	jsondoc.set(&o, "morphs", number(w.morphs))
	jsondoc.set(&o, "clips", number(w.clips))
	jsondoc.set(&o, "frames", number(w.frames))
	jsondoc.set(&o, "left_out", list(w.left))
	jsondoc.set(&o, "notes", list(w.notes))
	return jsondoc.to_string(o)
}

convert_command :: proc(file, to, model: string, clips: []string, animation_only: bool, split_clips := false, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	b := strings.builder_make()
	fmt.sbprintf(&b, "toolgun convert %s --to %s", shell_word(file != "" ? file : "FILE"), shell_word(to != "" ? to : "NEW.fbx"))
	if model != "" {
		fmt.sbprintf(&b, " --model %s", shell_word(model))
	}
	if len(clips) > 0 {
		fmt.sbprintf(&b, " --clips %s", shell_word(strings.join(clips, ",", context.temp_allocator)))
	}
	if animation_only {
		strings.write_string(&b, " --animation-only")
	}
	if split_clips {
		strings.write_string(&b, " --split-clips")
	}
	return strings.to_string(b)
}
