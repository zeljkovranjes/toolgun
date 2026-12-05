package unityimport

import "core:fmt"
import "core:math"
import "core:strings"

import "../../jsondoc"
import uf "../../formats/unity"
import "../importer"

// What the use case makes for the components that need files: models for
// meshes (with a renderer's materials), skinned characters, LOD groups and
// collision, and script names for the report. Each returns the model's
// s&box asset path, "" when it could not be made.
Models :: struct {
	data:            rawptr,
	mesh_model:      proc(data: rawptr, g: ^Graph, object: int, mesh: uf.Ref, materials: []uf.Ref) -> string,
	// The model drawn for skinned renderers gathered under root; at is the
	// object it is drawn on (the model's own root, root or below it); bones
	// lists the objects it took into its skeleton (left out of the tree when
	// nothing else hangs on them); sequence is a clip to loop ("" for none).
	skinned_model:   proc(data: rawptr, g: ^Graph, root: int, renderers: []int) -> (model: string, sequence: string, bones: []int, at: int),
	collision_model: proc(data: rawptr, g: ^Graph, object: int, mesh: uf.Ref, convex: bool) -> string,
	// A LOD group's model: per level the objects drawn (their mesh filters).
	lod_model:       proc(data: rawptr, g: ^Graph, group: int, levels: [][]int, heights: []f32) -> string,
	// A Terrain's s&box terrain: its storage written (the .terrain asset
	// path), the terrain, and where it sits from the Terrain's object
	// (convert_terrain).
	terrain:         proc(data: rawptr, g: ^Graph, object: int, terrain_data: uf.Ref) -> (storage: string, terrain: importer.Terrain, offset: [3]f32, ok: bool),
	script_name:     proc(data: rawptr, guid: string) -> string,
}

Pipeline :: enum u8 {
	Builtin,
	Universal,
	High_Definition,
}

Convert_Options :: struct {
	pipeline:         Pipeline,
	// GraphicsSettings.lightsUseLinearIntensity (the built-in pipeline's is off).
	linear_intensity: bool,
	// Scene: the first enabled camera is the main one.
	scene:            bool,
}

// A component the import has no s&box counterpart for.
Unsupported :: struct {
	object:    string,
	component: string,
}

Converted :: struct {
	tree:        importer.Scene_Tree,
	unsupported: [dynamic]Unsupported,
	// Counts of what was made, for the report.
	renderers:   int,
	skinned:     int,
	lights:      int,
	cameras:     int,
	colliders:   int,
	lod_groups:  int,
	terrains:    int,
}

convert :: proc(g: ^Graph, roots: []int, models: Models, options: Convert_Options, allocator := context.allocator) -> (out: Converted) {
	context.allocator = allocator
	out.unsupported = make([dynamic]Unsupported)
	n := len(g.objects)
	// Objects whose renderer a LOD group draws, and objects a skinned model
	// took as bones.
	in_lod := make([]bool, n, context.temp_allocator)
	folded := make([]bool, n, context.temp_allocator)
	skinned_root := make([]int, n, context.temp_allocator)
	for &r in skinned_root {
		r = -1
	}
	// LOD groups claim their renderers first.
	lod_levels := make(map[int][][]int, 8, context.temp_allocator)
	lod_heights := make(map[int][]f32, 8, context.temp_allocator)
	for o, i in g.objects {
		for c in o.components {
			if c.class_id != uf.CLASS_LOD_GROUP {
				continue
			}
			levels := make([dynamic][]int, context.temp_allocator)
			heights := make([dynamic]f32, context.temp_allocator)
			for lod in uf.items_of(c.body, "m_LODs") {
				objects := make([dynamic]int, context.temp_allocator)
				for item in uf.items_of(lod, "renderers") {
					target, _ := ref_target(g, c.scope, uf.ref_of(item, "renderer"))
					if target >= 0 && component_of(g.objects[target], uf.CLASS_MESH_FILTER) != nil {
						append(&objects, target)
						in_lod[target] = true
					}
				}
				append(&levels, objects[:])
				append(&heights, uf.f32_of(lod, "screenRelativeHeight"))
			}
			if len(levels) > 0 {
				lod_levels[i] = levels[:]
				lod_heights[i] = heights[:]
			}
		}
	}
	// Skinned renderers, gathered under their model's root.
	groups := make(map[int][dynamic]int, 8, context.temp_allocator)
	for o, i in g.objects {
		if component_of(o, uf.CLASS_SKINNED_MESH_RENDERER) == nil {
			continue
		}
		root := skin_root(g, i)
		list := groups[root]
		if list == nil {
			list = make([dynamic]int, context.temp_allocator)
		}
		append(&list, i)
		groups[root] = list
	}
	skinned_models := make(map[int][2]string, 8, context.temp_allocator)
	for root, list in groups {
		if models.skinned_model == nil {
			break
		}
		model, sequence, bones, at := models.skinned_model(models.data, g, root, list[:])
		if model == "" {
			continue
		}
		if at < 0 {
			at = root
		}
		skinned_models[at] = {model, sequence}
		for b in bones {
			if b != root && b >= 0 && b < n {
				folded[b] = true
			}
		}
		for r in list {
			if r != root {
				folded[r] = true
			}
		}
	}
	// A folded object stays when something it holds is not folded.
	keep := make([]bool, n, context.temp_allocator)
	for i := n - 1; i >= 0; i -= 1 {
		keep[i] = !folded[i] || has_own_components(g.objects[i])
		for c in g.objects[i].children {
			keep[i] ||= keep[c]
		}
	}
	main_camera := false
	Walk :: struct {
		g:           ^Graph,
		out:         ^Converted,
		models:      Models,
		options:     Convert_Options,
		keep:        []bool,
		in_lod:      []bool,
		skinned:     map[int][2]string,
		lod_levels:  map[int][][]int,
		lod_heights: map[int][]f32,
		main_camera: ^bool,
	}
	w := Walk{g, &out, models, options, keep, in_lod, skinned_models, lod_levels, lod_heights, &main_camera}
	walk :: proc(w: ^Walk, index, parent: int) {
		if !w.keep[index] {
			return
		}
		o := w.g.objects[index]
		t := &w.out.tree
		me := importer.add_object(t, o.name, parent)
		l := local_of(o)
		t.objects[me].position = to_sbox_position(l.position)
		t.objects[me].rotation = to_sbox_rotation(l.rotation)
		t.objects[me].scale = to_sbox_scale(l.scale)
		t.objects[me].enabled = is_active(o)
		if tag := uf.text_of(o.body, "m_TagString"); tag != "" && tag != "Untagged" {
			t.objects[me].tags = strings.to_lower(tag)
		}
		convert_components(w.g, index, me, w.out, w.models, w.options, w.in_lod[index], w.main_camera)
		if pair, ok := w.skinned[index]; ok {
			type, props := importer.skinned_renderer(pair[0], pair[1])
			importer.add_component(t, me, type, props)
			w.out.skinned += 1
		}
		if levels, ok := w.lod_levels[index]; ok && w.models.lod_model != nil {
			if model := w.models.lod_model(w.models.data, w.g, index, levels, w.lod_heights[index]); model != "" {
				type, props := importer.model_renderer(model)
				importer.add_component(t, me, type, props)
				w.out.lod_groups += 1
			}
		}
		for c in o.children {
			walk(w, c, me)
		}
	}
	for r in roots {
		walk(&w, r, -1)
	}
	return
}

// Components of an object besides its transform and what a skinned model
// takes over (its skinned renderer, a bone's nothing).
@(private = "file")
has_own_components :: proc(o: Game_Object) -> bool {
	for c in o.components {
		switch c.class_id {
		case -1, uf.CLASS_TRANSFORM, uf.CLASS_RECT_TRANSFORM, uf.CLASS_SKINNED_MESH_RENDERER, uf.CLASS_ANIMATOR:
		case:
			return true
		}
	}
	return false
}

// Where a skinned renderer's model is drawn: the nearest object above it
// (or itself) with an Animator or Animation; else the topmost object made
// from the same model; else its parent.
skin_root :: proc(g: ^Graph, renderer: int) -> int {
	for i := renderer; i >= 0; i = g.objects[i].parent {
		if component_of(g.objects[i], uf.CLASS_ANIMATOR) != nil || component_of(g.objects[i], uf.CLASS_ANIMATION) != nil {
			return i
		}
	}
	guid := g.objects[renderer].source.guid
	if guid != "" {
		top := -1
		for i := renderer; i >= 0; i = g.objects[i].parent {
			if g.objects[i].source.guid == guid {
				top = i
			}
		}
		if top >= 0 {
			return top
		}
	}
	if p := g.objects[renderer].parent; p >= 0 {
		return p
	}
	return renderer
}

@(private = "file")
convert_components :: proc(g: ^Graph, index, me: int, out: ^Converted, models: Models, options: Convert_Options, in_lod: bool, main_camera: ^bool) {
	o := g.objects[index]
	t := &out.tree
	scale := local_of(o).scale
	for c in o.components {
		enabled := uf.int_of(c.body, "m_Enabled", 1) != 0
		switch c.class_id {
		case -1, uf.CLASS_TRANSFORM, uf.CLASS_RECT_TRANSFORM, uf.CLASS_SKINNED_MESH_RENDERER, uf.CLASS_LOD_GROUP:
		case uf.CLASS_MESH_FILTER:
		case uf.CLASS_MESH_RENDERER:
			filter := component_of(o, uf.CLASS_MESH_FILTER)
			if filter == nil || in_lod || models.mesh_model == nil {
				continue
			}
			mesh := uf.ref_of(filter, "m_Mesh")
			if mesh.file_id == 0 {
				continue
			}
			materials := make([dynamic]uf.Ref, context.temp_allocator)
			for m in uf.items_of(c.body, "m_Materials") {
				append(&materials, uf.as_ref(m))
			}
			if model := models.mesh_model(models.data, g, index, mesh, materials[:]); model != "" {
				shadows := uf.int_of(c.body, "m_CastShadows", 1) != 0
				type, props := importer.model_renderer(model, cast_shadows = shadows)
				importer.add_component(t, me, type, props)
				out.renderers += 1
			}
		case uf.CLASS_LIGHT:
			kind: importer.Light_Kind
			switch uf.int_of(c.body, "m_Type", 2) {
			case 0:
				kind = .Spot
			case 1:
				kind = .Directional
			case 2:
				kind = .Point
			case:
				append(&out.unsupported, Unsupported{o.name, "Light (area)"})
				continue
			}
			color := light_color(c.body, kind, options)
			range_inches := uf.f32_of(c.body, "m_Range", 10) * INCHES_PER_METRE * max(abs(scale.x), abs(scale.y), abs(scale.z))
			outer := uf.f32_of(c.body, "m_SpotAngle", 30) * 0.5
			inner := uf.f32_of(c.body, "m_InnerSpotAngle", 0) * 0.5
			if inner <= 0 {
				inner = outer * 0.8
			}
			shadows := uf.int_of(uf.get(c.body, "m_Shadows"), "m_Type", 0) != 0
			type, props := importer.light(kind, color, range_inches, inner, outer, shadows)
			if kind != .Directional {
				// Unity's falloff, 1 / (1 + 25 (d / range)^2): s&box divides
				// its quadratic term by 10000 over inches.
				set_number(&props, "ConstantAttenuation", 1)
				set_number(&props, "LinearAttenuation", 0)
				set_number(&props, "Attenuation", 25 * 10000 / max(range_inches * range_inches, 1))
			}
			importer.add_component(t, me, type, props)
			out.lights += 1
		case uf.CLASS_CAMERA:
			if !enabled {
				continue
			}
			main := options.scene && !main_camera^
			main_camera^ ||= main
			bg := uf.color_of(c.body, "m_BackGroundColor", {0.19, 0.3, 0.47, 0})
			type, props := importer.camera(
				uf.f32_of(c.body, "field of view", 60),
				true,
				uf.f32_of(c.body, "near clip plane", 0.3) * INCHES_PER_METRE,
				uf.f32_of(c.body, "far clip plane", 1000) * INCHES_PER_METRE,
				uf.int_of(c.body, "orthographic") != 0,
				uf.f32_of(c.body, "orthographic size", 5) * 2 * INCHES_PER_METRE,
				{uf.srgb_to_linear(bg.r), uf.srgb_to_linear(bg.g), uf.srgb_to_linear(bg.b), 1},
				main,
			)
			importer.add_component(t, me, type, props)
			out.cameras += 1
		case uf.CLASS_BOX_COLLIDER:
			size := uf.vec3_of(c.body, "m_Size", {1, 1, 1})
			type, props := importer.box_collider(to_sbox_position(uf.vec3_of(c.body, "m_Center")), abs_vec(to_sbox_scale(size)) * INCHES_PER_METRE, trigger(c.body), false)
			importer.add_component(t, me, type, props)
			out.colliders += 1
		case uf.CLASS_SPHERE_COLLIDER:
			type, props := importer.sphere_collider(to_sbox_position(uf.vec3_of(c.body, "m_Center")), uf.f32_of(c.body, "m_Radius", 0.5) * INCHES_PER_METRE, trigger(c.body), false)
			importer.add_component(t, me, type, props)
			out.colliders += 1
		case uf.CLASS_CAPSULE_COLLIDER:
			center := uf.vec3_of(c.body, "m_Center")
			radius := uf.f32_of(c.body, "m_Radius", 0.5)
			height := uf.f32_of(c.body, "m_Height", 2)
			axis := [3]f32{}
			axis[clamp(uf.int_of(c.body, "m_Direction", 1), 0, 2)] = 1
			half := max(height * 0.5 - radius, 0)
			type, props := importer.capsule_collider(to_sbox_position(center - axis * half), to_sbox_position(center + axis * half), radius * INCHES_PER_METRE, trigger(c.body), false)
			importer.add_component(t, me, type, props)
			out.colliders += 1
		case uf.CLASS_MESH_COLLIDER:
			mesh := uf.ref_of(c.body, "m_Mesh")
			if mesh.file_id == 0 {
				if filter := component_of(o, uf.CLASS_MESH_FILTER); filter != nil {
					mesh = uf.ref_of(filter, "m_Mesh")
				}
			}
			if mesh.file_id == 0 || models.collision_model == nil {
				continue
			}
			if model := models.collision_model(models.data, g, index, mesh, uf.bool_of(c.body, "m_Convex")); model != "" {
				type, props := importer.model_collider(model, trigger(c.body), !has_rigidbody(o))
				importer.add_component(t, me, type, props)
				out.colliders += 1
			}
		case uf.CLASS_RIGIDBODY:
			type, props := importer.rigidbody(uf.f32_of(c.body, "m_Mass", 1), uf.bool_of(c.body, "m_UseGravity", true), uf.bool_of(c.body, "m_IsKinematic"), uf.f32_of(c.body, "m_Drag"), uf.f32_of(c.body, "m_AngularDrag", 0.05))
			importer.add_component(t, me, type, props)
		case uf.CLASS_ANIMATOR, uf.CLASS_ANIMATION:
		// Drawn by the skinned model, which carries the clips.
		case uf.CLASS_TERRAIN:
			data := uf.ref_of(c.body, "m_TerrainData")
			if data.file_id == 0 || models.terrain == nil {
				append(&out.unsupported, Unsupported{o.name, "Terrain (no TerrainData)"})
				continue
			}
			storage, terrain, offset, ok := models.terrain(models.data, g, index, data)
			if !ok {
				append(&out.unsupported, Unsupported{o.name, "Terrain (its TerrainData did not convert)"})
				continue
			}
			// s&box's terrain runs from the grid's far X edge (convert_terrain).
			child := importer.add_object(t, "Terrain", me)
			t.objects[child].position = to_sbox_position(offset)
			type, props := importer.terrain_component(terrain, storage)
			importer.add_component(t, child, type, props)
			out.terrains += 1
		case uf.CLASS_TERRAIN_COLLIDER:
		// s&box's Terrain collides itself.
		case uf.CLASS_MONO_BEHAVIOUR:
			name := "MonoBehaviour"
			script := uf.ref_of(c.body, "m_Script")
			if models.script_name != nil && script.guid != "" {
				if s := models.script_name(models.data, script.guid); s != "" {
					name = s
				}
			}
			append(&out.unsupported, Unsupported{o.name, name})
		case:
			name := uf.class_name(c.class_id)
			if name == "" {
				name = fmt.aprintf("class %d", c.class_id)
			}
			append(&out.unsupported, Unsupported{o.name, name})
		}
	}
}

@(private = "file")
trigger :: proc(body: ^uf.Node) -> bool {
	return uf.bool_of(body, "m_IsTrigger")
}

@(private = "file")
has_rigidbody :: proc(o: Game_Object) -> bool {
	return component_of(o, uf.CLASS_RIGIDBODY) != nil
}

@(private = "file")
abs_vec :: proc(v: [3]f32) -> [3]f32 {
	return {abs(v.x), abs(v.y), abs(v.z)}
}

@(private = "file")
set_number :: proc(props: ^jsondoc.Object, key: string, value: f32) {
	jsondoc.set(props, key, jsondoc.Number(importer.num(value)))
}

// A Unity light's colour and intensity as s&box's HDR LightColor (linear).
// Built-in without linear intensity: Unity takes (colour * intensity) to
// linear as a whole; URP, and built-in with linear intensity: linear colour
// times intensity. HDRP's physical units (lux for the sun, lumens else) are
// scaled so its defaults (100000 lux, 600 lm) land where the others' 1 does.
light_color :: proc(body: ^uf.Node, kind: importer.Light_Kind, options: Convert_Options) -> [3]f32 {
	color := uf.color_of(body, "m_Color")
	intensity := uf.f32_of(body, "m_Intensity", 1)
	out: [3]f32
	switch options.pipeline {
	case .Builtin:
		if options.linear_intensity {
			for k in 0 ..< 3 {
				out[k] = uf.srgb_to_linear(color[k]) * intensity
			}
		} else {
			for k in 0 ..< 3 {
				v := color[k] * intensity
				out[k] = v <= 1 ? uf.srgb_to_linear(v) : math.pow(v, 2.2)
			}
		}
	case .Universal:
		for k in 0 ..< 3 {
			out[k] = uf.srgb_to_linear(color[k]) * intensity
		}
	case .High_Definition:
		reference := kind == .Directional ? f32(100000) : f32(600)
		for k in 0 ..< 3 {
			out[k] = uf.srgb_to_linear(color[k]) * intensity / reference
		}
	}
	return out
}
