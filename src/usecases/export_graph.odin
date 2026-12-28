package usecases

import "core:crypto"
import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../domain"
import "../formats/vmdl"

// A preset owns a graph, not an armature. The authored model, its graph and
// the graph's clips all use the same DMX sources, scale and resource IDs.
@(private)
Export_Graph :: struct {
	preset: string,
	model_id, model_path: string,
	skel_id, skel_path, skel_file: string,
	path, file: string,
	clips: []domain.Preset_Graph_Clip,
	anim_files: []string,
	markup: Clip_Markup,
}

@(private)
plan_export_graph :: proc(s: Services, source: Retarget_Source, out, prefix, preset: string, clips: []Output_Clip, dmx_files: []string, files: ^[dynamic]Output_File) -> (g: Export_Graph, error: string) {
	if len(clips) == 0 || len(source.skeleton.bones) == 0 || len(source.meshes) == 0 {
		return {}, "a graph preset needs a rigged model and at least one selected clip"
	}
	g.preset = preset
	if strings.equal_fold(filepath.ext(preset), ".json") {
		data, ok := s.files.read_file(preset, context.temp_allocator)
		if !ok {
			return {}, fmt.aprintf("cannot read graph preset %s", preset)
		}
		g.preset = strings.trim_space(string(data))
		if !strings.has_prefix(g.preset, "{") {
			return {}, fmt.aprintf("%s: expected a JSON preset object", preset)
		}
	}
	meta :: proc(files: ^[dynamic]Output_File, path: string) -> string {
		random: [16]byte
		crypto.rand_bytes(random[:])
		id := vmdl.guid_text(random)
		append(files, Output_File{path = strings.concatenate({path, ".meta"}), kind = .Anim, note = id})
		return id
	}
	for i in 0 ..< len(files) {
		if files[i].kind == .Material {
			meta(files, files[i].path)
		}
	}
	g.model_path = sbox_path({prefix, filepath.base(out)})
	g.model_id = meta(files, out)
	folder := filepath.dir(out)
	stem := strings.to_lower(filepath.stem(out), context.temp_allocator)
	g.skel_file = join({folder, strings.concatenate({stem, ".skel"})})
	g.skel_path = sbox_path({prefix, filepath.base(g.skel_file)})
	append(files, Output_File{path = g.skel_file, kind = .Anim, note = "AnimGraph2 skeleton"})
	g.skel_id = meta(files, g.skel_file)
	g.file = join({folder, strings.concatenate({stem, ".ag"})})
	g.path = sbox_path({prefix, filepath.base(g.file)})
	append(files, Output_File{path = g.file, kind = .Graph, note = filepath.base(preset)})
	meta(files, g.file)
	g.markup = clip_markup_for(source, retarget_presets(s, context.temp_allocator), context.temp_allocator)
	g.clips = make([]domain.Preset_Graph_Clip, len(clips), context.temp_allocator)
	g.anim_files = make([]string, len(clips), context.temp_allocator)
	for c, i in clips {
		name := strings.concatenate({filepath.stem(dmx_files[i]), ".anim"})
		file := join({filepath.dir(dmx_files[i]), name})
		g.anim_files[i] = file
		append(files, Output_File{path = file, kind = .Anim, note = c.name})
		g.clips[i] = {name = c.name, from = c.from, id = meta(files, file), path = sbox_path({prefix, stem, "animations", name})}
	}
	return
}

// Measure the trimmed take, not the original timeline. classify_motion uses
// planted-foot travel for treadmill cycles, and ground travel otherwise.
@(private)
export_graph_motion :: proc(g: ^Export_Graph, index: int, clip: domain.Clip, entry: ^vmdl.Anim_Entry) {
	m := &g.markup
	hips := clip_markup_hips(m)
	motion := domain.classify_motion(m.skeleton, m.profile, hips, clip, domain.DEFAULT_FOOT_CONTACTS, standing = m.standing)
	g.clips[index].kind = motion.kind
	if motion.kind == .Walk || motion.kind == .Run || motion.kind == .Sprint {
		g.clips[index].speed = motion.speed / domain.INCH_METERS
	}
	if domain.clip_travels(m.skeleton, clip, hips, m.profile) {
		entry.extract_motion = {bone = m.skeleton.bones[hips].name, tx = true, ty = true}
	}
}

@(private)
write_export_graph :: proc(s: Services, g: Export_Graph, text, mesh: string, scale: f32, entries: []vmdl.Anim_Entry, additives: []string, files: []Output_File) -> string {
	if !write_bytes(s, g.skel_file, transmute([]byte)vmdl.write_skeleton_document(mesh, scale, context.temp_allocator)) {
		return fmt.aprintf("cannot write %s", g.skel_file)
	}
	for c, i in g.clips {
		doc := vmdl.Clip_Document{source = entries[i].source, skeleton = g.skel_path, scale = 1, entry = entries[i]}
		if slice.contains(additives, c.path) {
			doc.additive = "RelativeToSkeleton"
			doc.entry.extract_motion = {}
		}
		if !write_bytes(s, g.anim_files[i], transmute([]byte)vmdl.write_clip_document(doc, context.temp_allocator)) {
			return fmt.aprintf("cannot write %s", g.anim_files[i])
		}
	}
	if !write_bytes(s, g.file, transmute([]byte)text) {
		return fmt.aprintf("cannot write %s", g.file)
	}
	for f in files {
		if strings.has_suffix(f.path, ".meta") && !write_bytes(s, f.path, transmute([]byte)vmdl.write_resource_meta(f.note, context.temp_allocator)) {
			return fmt.aprintf("cannot write %s", f.path)
		}
	}
	return ""
}

@(private)
export_physics :: proc(s: Services, source: Retarget_Source, options: Export_Options, stem: string, notes: ^[dynamic]string) -> (hull: vmdl.Physics, sway: vmdl.Sway, error: string) {
	// A new ModelDoc applies its scale to both the mesh and the shapes.
	if options.fit_collision {
		shapes := domain.collision_build(engine_meshes(source), source.materials, {mode = .Hull}, context.temp_allocator)
		if len(shapes) == 0 {
			return {}, {}, "cannot fit a convex hull to this mesh"
		}
		hull = domain.collision_modeldoc(shapes, 1, stem, context.temp_allocator)
	}
	if options.sway {
		mapping, _ := retarget_detect(s, source.skeleton, retarget_presets(s, context.temp_allocator))
		chains, height := sway_chains({source = source, mapping = mapping, node_scale = 1}, context.temp_allocator)
		if count, bones := domain.sway_counts(chains[:]); bones > 0 {
			sway = domain.sway_modeldoc(chains[:], source.skeleton, height, 1, nil, context.temp_allocator, domain.sway_parts(source.skeleton, source.meshes, chains[:], mapping, context.temp_allocator))
			append(notes, fmt.aprintf("Sway: %d loose chains, %d bones. %s", count, bones, SWAY_RUNTIME_NOTE))
		} else {
			append(notes, "Sway: no loose chains detected. Use the Sway tool to choose bones manually.")
		}
	}
	return
}
