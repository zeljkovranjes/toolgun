package usecases

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../domain"
import "../domain/importer"
import "../formats/dmx"
import "../formats/kv3"
import "../formats/model"
import "../formats/texture"
import "../formats/vmdl"
import "../jsondoc"

// What a character that comes apart is written as: the model in its parts, on
// its own bones, with a body group for each piece; a .gibs file that lists the
// parts, what they hang from and the shapes their pieces fall as; and the
// component that does the rest in the game. The character's own model stays as
// it is.

GIBS_COMPONENT :: #load("../../library/gibs/ToolgunGibs.cs")
@(private)
GIBS_COMPONENT_FILE :: "Code/Toolgun/ToolgunGibs.cs"

// A body group is a bit of a 64 bit mask.
GIBS_MOST_BODY_PIECES :: 60

// Points a piece's shape may have on one bone.
@(private = "file")
SHAPE_POINTS :: 24

// The share of the model a part may hold and still come off a living body.
@(private = "file")
LIMB_MOST :: 0.3

// ---- insides --------------------------------------------------------------------------------

// What some pieces are like inside: "outside" for the material around the cut,
// "" for one made as kind says, else a material or a picture.
Gibs_Slot :: struct {
	from: string,
	kind: domain.Fracture_Inside,
}

// The inside a piece asks for: its part's own, or the model's.
@(private)
gibs_slot :: proc(settings: Gibs_Settings, p: domain.Fracture_Piece, surface: string) -> (slot: Gibs_Slot) {
	text := settings.inside
	if p.choice >= 0 && p.choice < len(settings.cut.choices) && settings.cut.choices[p.choice].inside != "" {
		text = settings.cut.choices[p.choice].inside
	}
	slot.kind = domain.fracture_inside(p.style, surface)
	if text == "auto" {
		return
	}
	for name, kind in domain.FRACTURE_INSIDE_NAMES {
		if name == text {
			slot.kind = kind
			return
		}
	}
	slot.from = text
	return
}

// A piece's mesh with its inside faces on the material of its slot, which come
// after the model's own; on the piece's outside material when it asks so.
gibs_piece_mesh :: proc(session: Gibs_Session, result: Gibs_Result, index: int, p: domain.Fracture_Piece, allocator := context.temp_allocator) -> domain.Mesh {
	own := len(session.source.materials)
	mesh := p.mesh
	mesh.parts = slice.clone(mesh.parts, allocator)
	slot := result.slot_of[index]
	for &part in mesh.parts {
		if part.material < own {
			continue
		}
		part.material = own + slot
		if result.slots[slot].from == "outside" {
			main := p.material
			for other in result.cut.pieces {
				main = main < 0 ? other.material : main
			}
			part.material = main >= 0 ? main : own + slot
		}
	}
	return mesh
}

// The picture a cut wears, as it is; ok is false when it cannot be read.
gibs_picture :: proc(s: Services, session: Gibs_Session, path: string, limit := 4096, allocator := context.allocator) -> (image: domain.Image, ok: bool) {
	file := path
	if s.files.kind(file) != .File {
		roots := session.source.roots != nil ? session.source.roots : content_roots(s, session.source.path, "")
		file = resolve(s, roots, path)
	}
	if file == "" {
		return
	}
	data := s.files.read_file(file, context.temp_allocator) or_return
	return texture.decode(data, file, limit, allocator)
}

// ---- parts ----------------------------------------------------------------------------------

@(private)
Body_File :: struct {
	name: string,
	data: []byte,
	kind: Output_File_Kind,
	note: string,
}

// A point as the cutter has it, in the space of the source's skeleton.
@(private = "file")
native_point :: proc(session: Gibs_Session, index: int, p: [3]f32, direction := false) -> [3]f32 {
	source := session.source
	q := direction ? p : p / session.inches
	if index < len(source.mesh_origins) {
		r := source.mesh_origins[index].render
		if !direction {
			q -= r.translation * (source.model_scale > 0 ? source.model_scale : 1)
		}
		if r.rotation != {} {
			q = model.rotate(conj(domain.qangle_rotation(r.rotation)), q)
		}
	}
	return source.skeleton.up_axis == .Y ? [3]f32{q.y, q.z, q.x} : q
}

// The files of a character's parts, by their names beside the model.
@(private)
gibs_body_files :: proc(s: Services, session: Gibs_Session, settings: Gibs_Settings, result: Gibs_Result, model_path, folder_path, stem: string, names: []string, unassigned: string, groups: kv3.Value, remaps: []vmdl.Material_Remap, notes: ^[dynamic]string) -> (files: []Body_File, error: string) {
	source := session.source
	count := len(result.cut.pieces)
	if count > GIBS_MOST_BODY_PIECES {
		return nil, fmt.aprintf("a character comes apart into %d pieces at most, and this is %d: ask for fewer", GIBS_MOST_BODY_PIECES, count)
	}
	out := make([dynamic]Body_File)
	skeleton := source.skeleton
	if domain.skeleton_scaled(skeleton) {
		skeleton = domain.rigid_skeleton(skeleton)
	}
	skinned := 0
	for m, i in source.meshes {
		if len(m.joints) > 0 {
			skinned = i
			break
		}
	}
	if len(skeleton.bones) == 0 {
		return nil, "the model has no bones: break it as a prop"
	}
	bones := make([]string, len(skeleton.bones), context.temp_allocator)
	for b, i in skeleton.bones {
		bones[i] = vmdl.bone_name(b.name)
	}

	// The model in its parts, on the character's own bones.
	meshes := make([]domain.Mesh, count, context.temp_allocator)
	mesh_names := make([]string, count, context.temp_allocator)
	for p, i in result.cut.pieces {
		m := gibs_piece_mesh(session, result, i, p)
		m.name = fmt.tprintf("piece_%02d_mesh", i + 1)
		m.positions = make([][3]f32, len(p.mesh.positions), context.temp_allocator)
		m.normals = make([][3]f32, len(p.mesh.normals), context.temp_allocator)
		for q, k in p.mesh.positions {
			m.positions[k] = native_point(session, skinned, q)
		}
		for n, k in p.mesh.normals {
			m.normals[k] = native_point(session, skinned, n, true)
		}
		if len(m.joints) != len(m.positions) {
			return nil, "the model's skin does not say which bones its parts move with"
		}
		meshes[i], mesh_names[i] = m, m.name
	}
	parity: i32 = 2
	render: vmdl.Render_Mesh
	if skinned < len(source.mesh_origins) {
		origin := source.mesh_origins[skinned]
		render = origin.render
		if strings.has_suffix(strings.to_lower(origin.file, context.temp_allocator), ".dmx") {
			if data, ok := s.files.read_file(origin.file, context.temp_allocator); ok {
				if own := dmx.forward_parity(data); own > 0 {
					parity = own
				}
			}
		}
	}
	fallback := make([]string, count, context.temp_allocator)
	for &f in fallback {
		f = unassigned
	}
	name := strings.concatenate({stem, "_gibs"}, context.temp_allocator)
	mesh_file := strings.concatenate({"gibs/", name, ".dmx"})
	parted_file := strings.concatenate({"gibs/", name, ".vmdl"})
	append(&out, Body_File{mesh_file, dmx.write_model(skeleton, meshes, names, name, allocator = context.temp_allocator, forward_parity = parity, unassigned = fallback), .Mesh, "the character in its parts"})
	parted := vmdl.Parted_Model {
		mesh_file   = sbox_path({folder_path, mesh_file}, context.temp_allocator),
		meshes      = mesh_names,
		rotation    = render.rotation,
		translation = render.translation * (source.model_scale > 0 ? source.model_scale : 1),
		scale       = session.inches,
		materials   = groups,
		remaps      = remaps,
	}
	append(&out, Body_File{parted_file, transmute([]byte)vmdl.write_parted_model(parted, context.temp_allocator), .Model, fmt.aprintf("%d pieces to hide and show", count)})

	// What each part hangs from, and how its pieces fall.
	rest := make([]domain.Transform, len(skeleton.bones), context.temp_allocator)
	model.rest_world(skeleton, rest)
	total: f64
	sections := max(len(result.cut.sections), 1)
	volumes := make([]f64, sections, context.temp_allocator)
	for p in result.cut.pieces {
		total += p.volume
		volumes[p.section] += p.volume
	}
	// A part with all that is on it.
	with := slice.clone(volumes, context.temp_allocator)
	for i := len(result.cut.sections) - 1; i >= 0; i -= 1 {
		if from := result.cut.sections[i].from; from >= 0 {
			with[from] += with[i]
		}
	}
	parts := make(jsondoc.Array, context.temp_allocator)
	for k in 0 ..< sections {
		context.allocator = context.temp_allocator
		section: domain.Fracture_Section
		section.from = -1
		if k < len(result.cut.sections) {
			section = result.cut.sections[k]
		}
		pieces := make(jsondoc.Array)
		weight := make([]f32, len(bones))
		for p, i in result.cut.pieces {
			if p.section != k {
				continue
			}
			strongest := make([]i32, len(meshes[i].positions))
			mine := make([]f32, len(bones))
			for &best, v in strongest {
				best = -1
				w: f32
				for j in 0 ..< 4 {
					if at := int(meshes[i].joints[v][j]); meshes[i].weights[v][j] > w && at < len(bones) {
						best, w = i32(at), meshes[i].weights[v][j]
					}
				}
			}
			// By how much of its surface each bone moves, not by points: a cut
			// has many of those in a small place.
			mesh := meshes[i]
			for at := 0; at + 2 < len(mesh.indices); at += 3 {
				corner := [3]u32{mesh.indices[at], mesh.indices[at + 1], mesh.indices[at + 2]}
				a, b, c := mesh.positions[corner[0]], mesh.positions[corner[1]], mesh.positions[corner[2]]
				area := linalg.length(linalg.cross(b - a, c - a))
				for v in corner {
					if best := strongest[v]; best >= 0 {
						mine[best] += area
						weight[best] += area
					}
				}
			}
			hulls := piece_shapes(meshes[i], strongest, skeleton, rest, bones, session.inches)
			o := make(jsondoc.Object)
			jsondoc.set(&o, "Group", vmdl.parted_group(mesh_names[i]))
			jsondoc.set(&o, "Bone", bones[most(mine)])
			jsondoc.set(&o, "Mass", jsondoc.Number(fmt.tprintf("%.4g", result.bodies[i].mass)))
			jsondoc.set(&o, "Surface", strings.concatenate({"surfaces/", result.bodies[i].surface, ".surface"}))
			jsondoc.set(&o, "Hulls", hulls)
			append(&pieces, o)
		}
		o := make(jsondoc.Object)
		title := section.name != "" ? section.name : k == 0 ? "body" : fmt.tprintf("part_%d", k)
		jsondoc.set(&o, "Name", title)
		jsondoc.set(&o, "Bone", section.bone != "" ? section.bone : bones[most(weight)])
		jsondoc.set(&o, "On", jsondoc.Number(fmt.tprintf("%d", section.from)))
		head := section.name == "head"
		for limb in session.named {
			head ||= limb.kind == .Head && section.bone == bones[limb.chain[0]]
		}
		off := section.from >= 0 && !head && section.name != "chest" && with[k] < LIMB_MOST * total
		jsondoc.set(&o, "ComesOff", string(off ? "Shot" : "Death"))
		jsondoc.set(&o, "Pieces", pieces)
		append(&parts, o)
	}
	set: jsondoc.Object
	set.allocator = context.temp_allocator
	jsondoc.set(&set, "Model", sbox_path({folder_path, parted_file}, context.temp_allocator))
	jsondoc.set(&set, "Parts", parts)
	jsondoc.set(&set, "__references", jsondoc.Array{})
	jsondoc.set(&set, "__version", jsondoc.Number("0"))
	set_file := strings.concatenate({stem, ".gibs"})
	append(&out, Body_File{set_file, transmute([]byte)jsondoc.to_string(set, context.temp_allocator), .Model, "for the Gibs component"})

	if settings.prefab {
		// Without a ragdoll there is nothing it could lie as.
		limp := len(source.physics.joints) > 0
		append(&out, Body_File{strings.concatenate({stem, "_gibs.prefab"}), transmute([]byte)gibs_body_prefab(model_path, sbox_path({folder_path, set_file}, context.temp_allocator), stem, limp), .Model, "the character with the Gibs component"})
		append(notes, limp ? "in its prefab an explosion or a very hard hit breaks it apart, and any other death leaves it limp (Break: HardHits on the Gibs component)" : "in its prefab every death breaks it apart, as it has no ragdoll to lie limp with (Break: Always on the Gibs component)")
	}
	return out[:], ""
}

@(private = "file")
most :: proc(values: []f32) -> (at: int) {
	for v, i in values {
		if v > values[at] {
			at = i
		}
	}
	return
}

// A piece's shapes: a hull about the skin of each bone in it, in that bone's
// space, so a bent arm falls bent. What a bone has too little of goes to its
// parent's.
@(private = "file")
piece_shapes :: proc(m: domain.Mesh, strongest: []i32, skeleton: domain.Skeleton, rest: []domain.Transform, bones: []string, inches: f32) -> jsondoc.Array {
	context.allocator = context.temp_allocator
	clouds := make([][dynamic][3]f64, len(bones))
	lo, hi := ([3]f32)(max(f32)), ([3]f32)(min(f32))
	for p, v in m.positions {
		if strongest[v] >= 0 {
			append(&clouds[strongest[v]], [3]f64{f64(p.x), f64(p.y), f64(p.z)})
			lo, hi = linalg.min(lo, p), linalg.max(hi, p)
		}
	}
	size := linalg.length(hi - lo)
	reach :: proc(points: [][3]f64) -> f32 {
		lo, hi := ([3]f64)(math.F64_MAX), ([3]f64)(-math.F64_MAX)
		for p in points {
			lo, hi = linalg.min(lo, p), linalg.max(hi, p)
		}
		return f32(linalg.length(hi - lo))
	}
	for i := len(bones) - 1; i >= 0; i -= 1 {
		if len(clouds[i]) == 0 || len(clouds[i]) >= 12 && reach(clouds[i][:]) > 0.2 * size {
			continue
		}
		// Up to the nearest bone above that has skin here, else to the most.
		to := skeleton.bones[i].parent
		for to >= 0 && len(clouds[to]) == 0 {
			to = skeleton.bones[to].parent
		}
		if to < 0 {
			for c, k in clouds {
				if k != i && len(c) > 0 && (to < 0 || len(c) > len(clouds[to])) {
					to = k
				}
			}
		}
		if to >= 0 {
			append(&clouds[to], ..clouds[i][:])
			clear(&clouds[i])
		}
	}
	hulls := make(jsondoc.Array)
	for cloud, i in clouds {
		if len(cloud) < 4 {
			continue
		}
		hull := domain.convex_hull(cloud[:], SHAPE_POINTS)
		if len(hull.points) < 4 {
			continue
		}
		turn := conj(rest[i].rotation)
		points := make(jsondoc.Array)
		for p in hull.points {
			q := model.rotate(turn, [3]f32{f32(p.x), f32(p.y), f32(p.z)} - rest[i].translation) * inches
			append(&points, fmt.tprintf("%.4g,%.4g,%.4g", q.x, q.y, q.z))
		}
		o := make(jsondoc.Object)
		jsondoc.set(&o, "Bone", bones[i])
		jsondoc.set(&o, "Points", points)
		append(&hulls, o)
	}
	return hulls
}

@(private = "file")
gibs_body_prefab :: proc(model_path, set_path, name: string, limp: bool) -> string {
	context.allocator = context.temp_allocator
	tree: importer.Scene_Tree
	root := importer.add_object(&tree, name, -1)
	body := make(jsondoc.Object)
	jsondoc.set(&body, "BodyGroups", jsondoc.Number(fmt.tprintf("%d", max(u64))))
	jsondoc.set(&body, "Model", model_path)
	jsondoc.set(&body, "Tint", importer.color_text({1, 1, 1, 1}))
	jsondoc.set(&body, "UseAnimGraph", true)
	importer.add_component(&tree, root, "Sandbox.SkinnedModelRenderer", body)
	gibs := make(jsondoc.Object)
	jsondoc.set(&gibs, "Gibs", set_path)
	jsondoc.set(&gibs, "Break", string(limp ? "HardHits" : "Always"))
	importer.add_component(&tree, root, "Sandbox.ToolgunGibs", gibs)
	health := make(jsondoc.Object)
	jsondoc.set(&health, "Health", jsondoc.Number("100"))
	importer.add_component(&tree, root, "Sandbox.ToolgunGibsHealth", health)
	return importer.write_prefab(&tree, root, model_path)
}

// Where a file of Toolgun's own code goes in the model's project, "" when the
// model is in none.
@(private)
project_code_path :: proc(s: Services, layout: Output_Layout, file: string) -> string {
	if !strings.equal_fold(filepath.base(layout.root), "Assets") {
		return ""
	}
	project := hold_project(s, filepath.dir(layout.root), context.temp_allocator)
	return project != "" ? join({project, file}) : ""
}
