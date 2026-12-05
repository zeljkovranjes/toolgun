package godotimport

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:strings"

import gd "../../formats/godot"
import "../../jsondoc"
import "../importer"

// An instanced scene as s&box GameObjects: every 3D node an object with its
// transform; MeshInstance3D a Model Renderer, an instanced model file a
// (Skinned) Model Renderer, Camera3D a camera, the three lights lights,
// CollisionShape3D a collider (static under a StaticBody3D or a character,
// a trigger under an Area3D), RigidBody3D a Rigidbody, a GridMap its cells
// as one model, WorldEnvironment a sky, ambient light and fog. What has no
// counterpart (scripts, particles, audio, probes) is reported.

// A material a renderer draws a surface with; value Nil for the mesh's own.
Material_Ref :: struct {
	file:  ^File,
	value: gd.Value,
}

// The models a conversion asks the use case for.
Models :: struct {
	data:       rawptr,
	// A model file instanced at a node: its .vmdl, whether it has bones
	// (a Skinned Model Renderer) and the clip it plays first.
	model_file: proc(data: rawptr, path: string) -> (vmdl: string, skinned: bool, sequence: string),
	// A mesh resource drawn with materials (per surface): its .vmdl.
	mesh:       proc(data: rawptr, mesh: Res, materials: []Material_Ref) -> string,
	// A convex or concave shape as a collision model.
	shape:      proc(data: rawptr, shape: Res) -> string,
	// A GridMap's cells as one model: its .vmdl ("" when it draws nothing).
	grid:       proc(data: rawptr, t: ^Tree, node: int) -> string,
	// A skeleton built in a scene (Godot 3's characters) with the clips of
	// the AnimationPlayer beside it, as one model rooted at node: its .vmdl
	// and the clip it plays first.
	rig:        proc(data: rawptr, t: ^Tree, node: int) -> (vmdl: string, sequence: string),
}

Convert_Options :: struct {
	scene:          bool,
	// The project draws lights in physical units (lumens and lux).
	physical_light: bool,
}

Unsupported :: struct {
	object:    string,
	component: string,
}

Converted :: struct {
	tree:        importer.Scene_Tree,
	unsupported: [dynamic]Unsupported,
	notes:       [dynamic]string,
	renderers:   int,
	lights:      int,
	colliders:   int,
	cameras:     int,
}

@(private)
Converter :: struct {
	l:       Loader,
	t:       ^Tree,
	models:  Models,
	options: Convert_Options,
	out:     ^Converted,
	main_camera: bool,
	// Inside a rig made one model: its meshes and clips are in it.
	in_rig:  bool,
}

// Whether a node roots a skeleton built in the scene that its own
// AnimationPlayer (a child) moves: the player and enemy of Godot 3's
// platformer. Model files are rigs of their own (their node's model).
@(private)
is_rig_root :: proc(t: ^Tree, node: int) -> bool {
	clips := false
	for c in t.nodes[node].children {
		n := &t.nodes[c]
		if n.type != "AnimationPlayer" {
			continue
		}
		for p in n.props {
			if strings.has_prefix(p.name, "anims/") || strings.has_prefix(p.name, "libraries") {
				clips = true
			}
		}
	}
	if !clips {
		return false
	}
	has_skeleton :: proc(t: ^Tree, i: int) -> bool {
		n := &t.nodes[i]
		if n.model != "" {
			return false
		}
		if n.type == "Skeleton3D" {
			return true
		}
		for c in n.children {
			if has_skeleton(t, c) {
				return true
			}
		}
		return false
	}
	return has_skeleton(t, node)
}

// Nodes left out with their children: 2D and UI.
@(private)
is_2d :: proc(type: string) -> bool {
	switch type {
	case "Control", "CanvasLayer", "Node2D", "Label", "Button", "Panel", "TextureRect", "ColorRect", "RichTextLabel", "CanvasModulate", "ParallaxBackground", "TouchScreenButton", "SubViewport", "Viewport":
		return true
	}
	return strings.has_suffix(type, "2D") || strings.has_suffix(type, "Container") || strings.has_suffix(type, "Button") || strings.has_suffix(type, "Box") && !strings.has_suffix(type, "3D")
}

convert :: proc(l: Loader, t: ^Tree, root: int, models: Models, options: Convert_Options, allocator := context.allocator) -> (out: Converted) {
	context.allocator = allocator
	out.tree.objects = make([dynamic]importer.Scene_Object)
	out.tree.roots = make([dynamic]int)
	out.unsupported = make([dynamic]Unsupported)
	out.notes = make([dynamic]string)
	if root < 0 {
		return
	}
	c := Converter {
		l       = l,
		t       = t,
		models  = models,
		options = options,
		out     = &out,
	}
	convert_node(&c, root, -1, "")
	return
}

@(private)
body_of :: proc(t: ^Tree, node: int) -> (body: int, type: string) {
	for p := t.nodes[node].parent; p >= 0; p = t.nodes[p].parent {
		switch t.nodes[p].type {
		case "StaticBody3D", "RigidBody3D", "CharacterBody3D", "Area3D", "AnimatableBody3D", "VehicleBody3D", "PhysicalBone3D":
			return p, t.nodes[p].type
		}
	}
	return -1, ""
}

@(private)
convert_node :: proc(c: ^Converter, index: int, parent: int, path: string) {
	n := &c.t.nodes[index]
	if is_2d(n.type) {
		return
	}
	t := &c.out.tree
	o := importer.add_object(t, n.name, parent)
	here := strings.concatenate({path, "/", n.name})
	local := local_transform(n)
	position, rotation, scale := to_sbox_transform(local)
	t.objects[o].position = position
	t.objects[o].rotation = rotation
	t.objects[o].scale = scale
	t.objects[o].enabled = gd.as_bool(prop_value(n, "visible"), true)
	// Cameras and lights look the other way: their component sits on a
	// child turned half a turn, so the node's own children keep theirs.
	looking := o
	switch n.type {
	case "Camera3D", "DirectionalLight3D", "SpotLight3D":
		looking = importer.add_object(t, n.name, o)
		t.objects[looking].rotation = LOOK_FIX
	}
	if s, has := prop(n, "script"); has && s.value.kind != .Nil {
		script := ext_path(s.file, s.value)
		kind := strings.has_suffix(script, ".cs") ? "C# script" : "GDScript"
		if script == "" {
			script = "built in"
		}
		append(&c.out.unsupported, Unsupported{here, fmt.aprintf("%s %s", kind, filepath.base(script))})
	}
	if n.model != "" {
		vmdl, skinned, sequence := c.models.model_file(c.models.data, n.model)
		if vmdl != "" {
			if skinned {
				type, props := importer.skinned_renderer(vmdl, sequence)
				importer.add_component(t, o, type, props)
			} else {
				type, props := importer.model_renderer(vmdl)
				importer.add_component(t, o, type, props)
			}
			c.out.renderers += 1
		}
	}
	rig_here := false
	if !c.in_rig && c.models.rig != nil && is_rig_root(c.t, index) {
		if vmdl, sequence := c.models.rig(c.models.data, c.t, index); vmdl != "" {
			type, props := importer.skinned_renderer(vmdl, sequence)
			importer.add_component(t, o, type, props)
			c.out.renderers += 1
			c.in_rig, rig_here = true, true
		}
	}
	switch n.type {
	case "MeshInstance3D":
		if !c.in_rig {
			mesh_renderer(c, index, o)
		}
	case "CSGBox3D", "CSGSphere3D", "CSGCylinder3D", "CSGTorus3D", "CSGMesh3D", "CSGPolygon3D", "CSGCombiner3D":
		append(&c.out.unsupported, Unsupported{here, fmt.aprintf("%s (CSG: bake it to a mesh in Godot)", n.type)})
	case "Camera3D":
		camera(c, index, looking)
	case "DirectionalLight3D", "OmniLight3D", "SpotLight3D":
		light(c, index, looking, here)
	case "CollisionShape3D":
		collider(c, index, o, here)
	case "RigidBody3D", "VehicleBody3D":
		props := n
		mass := f32(gd.as_f64(prop_value(props, "mass"), 1))
		gravity := f32(gd.as_f64(prop_value(props, "gravity_scale"), 1)) != 0
		frozen := gd.as_bool(prop_value(props, "freeze"), false) || gd.as_int(prop_value(props, "mode"), 0) == 1
		linear := f32(gd.as_f64(prop_value(props, "linear_damp"), 0))
		angular := f32(gd.as_f64(prop_value(props, "angular_damp"), 0))
		type, body := importer.rigidbody(mass, gravity, frozen, linear, angular)
		importer.add_component(t, o, type, body)
		if n.type == "VehicleBody3D" {
			append(&c.out.unsupported, Unsupported{here, "VehicleBody3D (its driving; the body is a Rigidbody)"})
		}
	case "GridMap":
		if vmdl := c.models.grid(c.models.data, c.t, index); vmdl != "" {
			type, props := importer.model_renderer(vmdl)
			importer.add_component(t, o, type, props)
			type2, props2 := importer.model_collider(vmdl, false, true)
			importer.add_component(t, o, type2, props2)
			c.out.renderers += 1
			c.out.colliders += 1
		}
	case "WorldEnvironment":
		environment(c, index, o, here)
	case "Node3D", "Node", "Skeleton3D", "StaticBody3D", "CharacterBody3D", "Area3D", "AnimatableBody3D", "Marker3D", "BoneAttachment3D", "RemoteTransform3D", "":
	case "AnimationPlayer":
		if n.parent >= 0 && c.t.nodes[n.parent].model == "" && !c.in_rig {
			append(&c.out.unsupported, Unsupported{here, "AnimationPlayer (its clips play on the model they came with)"})
		}
	case:
		append(&c.out.unsupported, Unsupported{here, n.type})
	}
	for child in n.children {
		convert_node(c, child, o, here)
	}
	if rig_here {
		c.in_rig = false
	}
}

@(private)
mesh_renderer :: proc(c: ^Converter, index: int, o: int) {
	n := &c.t.nodes[index]
	bound, has := prop(n, "mesh")
	if !has || bound.value.kind == .Nil {
		return
	}
	r, ok := resolve(c.l, bound.file, bound.value)
	if !ok {
		append(&c.out.notes, fmt.aprintf("%s: its mesh cannot be read", n.name))
		return
	}
	// Per surface: the node's override for every surface, its per-surface
	// overrides, else the mesh's own.
	materials := make([dynamic]Material_Ref, context.temp_allocator)
	whole, has_whole := prop(n, "material_override")
	for k in 0 ..< 32 {
		ref := Material_Ref{}
		if has_whole && whole.value.kind != .Nil {
			ref = {whole.file, whole.value}
		} else if s, has_s := prop(n, fmt.tprintf("surface_material_override/%d", k)); has_s && s.value.kind != .Nil {
			ref = {s.file, s.value}
		} else if s3, has_s3 := prop(n, fmt.tprintf("material/%d", k)); has_s3 && s3.value.kind != .Nil {
			ref = {s3.file, s3.value}
		}
		append(&materials, ref)
	}
	vmdl := c.models.mesh(c.models.data, r, materials[:])
	if vmdl == "" {
		return
	}
	shadows := gd.as_int(prop_value(n, "cast_shadow"), 1) != 0
	type, props := importer.model_renderer(vmdl, cast_shadows = shadows)
	importer.add_component(&c.out.tree, o, type, props)
	c.out.renderers += 1
}

@(private)
camera :: proc(c: ^Converter, index: int, o: int) {
	n := &c.t.nodes[index]
	fov := f32(gd.as_f64(prop_value(n, "fov"), 75))
	near := f32(gd.as_f64(prop_value(n, "near"), 0.05))
	far := f32(gd.as_f64(prop_value(n, "far"), 4000))
	ortho := gd.as_int(prop_value(n, "projection"), 0) == 1
	size := f32(gd.as_f64(prop_value(n, "size"), 1))
	vertical := gd.as_int(prop_value(n, "keep_aspect"), 1) == 1
	current := gd.as_bool(prop_value(n, "current"), false)
	main := !c.main_camera && (current || c.out.cameras == 0)
	if main {
		c.main_camera = true
	}
	type, props := importer.camera(fov, vertical, inches(near), inches(far), ortho, inches(size), {0, 0, 0, 1}, main)
	importer.add_component(&c.out.tree, o, type, props)
	c.out.cameras += 1
}

// A Godot light's colour and energy as s&box's HDR LightColor (linear),
// and a point or spot light's falloff fitted to Godot's: Godot's
// intensity, energy * d^-attenuation (d in metres) windowed to 0 at the
// range, matched at 1 m and at half the range by s&box's
// 1 / (1 + k (d / 100 in)^2).
@(private)
light :: proc(c: ^Converter, index: int, o: int, here: string) {
	n := &c.t.nodes[index]
	color := gd.color(prop_value(n, "light_color"), {1, 1, 1, 1})
	energy := f32(gd.as_f64(prop_value(n, "light_energy"), 1))
	if gd.as_bool(prop_value(n, "light_negative"), false) {
		append(&c.out.unsupported, Unsupported{here, fmt.aprintf("%s (negative light)", n.type)})
		return
	}
	kind: importer.Light_Kind
	range_m: f32 = 5
	attenuation: f32 = 1
	switch n.type {
	case "DirectionalLight3D":
		kind = .Directional
		if c.options.physical_light {
			energy *= f32(gd.as_f64(prop_value(n, "light_intensity_lux"), 100000)) / 100000
		}
	case "OmniLight3D":
		kind = .Point
		range_m = f32(gd.as_f64(prop_value(n, "omni_range"), 5))
		attenuation = f32(gd.as_f64(prop_value(n, "omni_attenuation"), 1))
	case "SpotLight3D":
		kind = .Spot
		range_m = f32(gd.as_f64(prop_value(n, "spot_range"), 5))
		attenuation = f32(gd.as_f64(prop_value(n, "spot_attenuation"), 1))
	}
	if kind != .Directional && c.options.physical_light {
		energy *= f32(gd.as_f64(prop_value(n, "light_intensity_lumens"), 1000)) / 1000
	}
	linear := [3]f32{srgb_to_linear(color.r), srgb_to_linear(color.g), srgb_to_linear(color.b)} * energy
	shadows := gd.as_bool(prop_value(n, "shadow_enabled"), false)
	outer := f32(gd.as_f64(prop_value(n, "spot_angle"), 45))
	inner := outer * 0.8
	brightness: f32 = 1
	k: f32 = 0
	if kind != .Directional {
		// u = k * 0.155 (1 m in hundreds of inches, squared).
		h := max(range_m * 0.5, 0.01)
		g := 0.879 * math.pow(h, -attenuation)
		u := (g - 1) / (1 - g * h * h)
		if !(u > 0.01) || math.is_nan(u) {
			u = 0.01
		}
		k = u / 0.155
		brightness = 1 + u
	}
	type, props := importer.light(kind, linear * brightness, inches(range_m), inner, outer, shadows)
	if kind != .Directional {
		jsondoc.set(&props, "ConstantAttenuation", jsondoc.Number("1"))
		jsondoc.set(&props, "LinearAttenuation", jsondoc.Number("0"))
		jsondoc.set(&props, "Attenuation", jsondoc.Number(importer.num(k)))
	}
	importer.add_component(&c.out.tree, o, type, props)
	c.out.lights += 1
}

@(private)
hull_collider :: proc(type: string, center: [3]f32, size: [3]f32, height, radius: f32, trigger, static: bool) -> (string, jsondoc.Object) {
	c := make(jsondoc.Object)
	jsondoc.set(&c, "BoxSize", importer.vec3_text(size))
	jsondoc.set(&c, "Center", importer.vec3_text(center))
	jsondoc.set(&c, "Height", jsondoc.Number(importer.num(height)))
	jsondoc.set(&c, "IsTrigger", trigger)
	jsondoc.set(&c, "Radius", jsondoc.Number(importer.num(radius)))
	jsondoc.set(&c, "Radius2", jsondoc.Number(importer.num(radius)))
	jsondoc.set(&c, "Slices", jsondoc.Number("16"))
	jsondoc.set(&c, "Static", static)
	jsondoc.set(&c, "Type", type)
	return "Sandbox.HullCollider", c
}

@(private)
collider :: proc(c: ^Converter, index: int, o: int, here: string) {
	n := &c.t.nodes[index]
	if gd.as_bool(prop_value(n, "disabled"), false) {
		return
	}
	_, body := body_of(c.t, index)
	if body == "" {
		append(&c.out.notes, fmt.aprintf("%s: a collision shape under no body, left out", here))
		return
	}
	trigger := body == "Area3D"
	static := body != "RigidBody3D" && body != "VehicleBody3D"
	bound, has := prop(n, "shape")
	if !has {
		return
	}
	r, ok := resolve(c.l, bound.file, bound.value)
	if !ok {
		return
	}
	res := res_resource(r)
	old := r.file.doc.major < 4
	t := &c.out.tree
	switch res.type {
	case "BoxShape3D":
		size := old ? gd.vec3_of(res.props, "extents", {1, 1, 1}) * 2 : gd.vec3_of(res.props, "size", {1, 1, 1})
		type, props := importer.box_collider({}, to_sbox_scale(size) * INCHES_PER_METRE, trigger, static)
		importer.add_component(t, o, type, props)
	case "SphereShape3D":
		radius := gd.f32_of(res.props, "radius", old ? 1 : 0.5)
		type, props := importer.sphere_collider({}, inches(radius), trigger, static)
		importer.add_component(t, o, type, props)
	case "CapsuleShape3D":
		radius := gd.f32_of(res.props, "radius", old ? 1 : 0.5)
		start, end: [3]f32
		if old {
			// Along Z, its height the part between the caps.
			half := gd.f32_of(res.props, "height", 1) * 0.5
			start, end = to_sbox_position({0, 0, -half}), to_sbox_position({0, 0, half})
		} else {
			half := max(gd.f32_of(res.props, "height", 2) * 0.5 - radius, 0)
			start, end = to_sbox_position({0, -half, 0}), to_sbox_position({0, half, 0})
		}
		type, props := importer.capsule_collider(start, end, inches(radius), trigger, static)
		importer.add_component(t, o, type, props)
	case "CylinderShape3D":
		radius := gd.f32_of(res.props, "radius", old ? 1 : 0.5)
		height := gd.f32_of(res.props, "height", 2)
		type, props := hull_collider("Cylinder", {}, {}, inches(height), inches(radius), trigger, static)
		importer.add_component(t, o, type, props)
	case "ConvexPolygonShape3D", "ConcavePolygonShape3D", "HeightMapShape3D":
		vmdl := c.models.shape(c.models.data, r)
		if vmdl == "" {
			return
		}
		type, props := importer.model_collider(vmdl, trigger, static || res.type != "ConvexPolygonShape3D")
		importer.add_component(t, o, type, props)
		if res.type != "ConvexPolygonShape3D" && !static {
			append(&c.out.notes, fmt.aprintf("%s: a concave shape on a moving body is static in s&box", here))
		}
	case "WorldBoundaryShape3D":
		// An endless plane: a wide, thin box under it.
		type, props := importer.box_collider({0, 0, -inches(0.5)}, {inches(2000), inches(2000), inches(1)}, trigger, static)
		importer.add_component(t, o, type, props)
		append(&c.out.notes, fmt.aprintf("%s: an endless plane is a 2 km box", here))
	case:
		append(&c.out.unsupported, Unsupported{here, res.type})
		return
	}
	c.out.colliders += 1
}

// WorldEnvironment: a sky, the ambient light and fog in s&box's
// components; the rest of the Environment (tonemapping, glow, SSAO, SDFGI)
// in the notes.
@(private)
environment :: proc(c: ^Converter, index: int, o: int, here: string) {
	n := &c.t.nodes[index]
	bound, has := prop(n, "environment")
	if !has {
		return
	}
	r, ok := resolve(c.l, bound.file, bound.value)
	if !ok {
		return
	}
	env := res_resource(r).props
	t := &c.out.tree
	old := r.file.doc.major < 4
	// The sky's colours, where a procedural sky gives them.
	sky_top := [4]f32{0.385, 0.454, 0.55, 1}
	sky_horizon := [4]f32{0.6463, 0.6558, 0.6708, 1}
	if sv, has_sky := gd.get(env, old ? "background_sky" : "sky"); has_sky {
		if sr, sok := resolve(c.l, r.file, sv); sok {
			sky := res_resource(sr)
			material := sky
			if mv, has_material := gd.get(sky.props, "sky_material"); has_material {
				if mr, mok := resolve(c.l, sr.file, mv); mok {
					material = res_resource(mr)
				}
			}
			sky_top = gd.color_of(material.props, "sky_top_color", sky_top)
			sky_horizon = gd.color_of(material.props, "sky_horizon_color", sky_horizon)
			append(&c.out.notes, fmt.aprintf("%s: the %s is s&box's default sky, tinted", here, material.type))
		}
	}
	background := gd.int_of(env, old ? "background_mode" : "background_mode", 0)
	if background == 2 || old && background == 3 {
		props := make(jsondoc.Object)
		jsondoc.set(&props, "SkyIndirectLighting", true)
		jsondoc.set(&props, "SkyMaterial", string("materials/skybox/skybox_day_01.vmat"))
		tint := linear_color((sky_top + sky_horizon) * 0.5)
		peak := max(tint.r, tint.g, tint.b, 0.001)
		jsondoc.set(&props, "Tint", importer.color_text({tint.r / peak, tint.g / peak, tint.b / peak, 1}))
		importer.add_component(t, o, "Sandbox.SkyBox2D", props)
	} else if background == 1 {
		append(&c.out.notes, fmt.aprintf("%s: a plain background colour (set the camera's background)", here))
	}
	// Ambient light: its colour times its energy.
	source := gd.int_of(env, "ambient_light_source", 0)
	ambient := gd.color_of(env, "ambient_light_color", {0, 0, 0, 1})
	energy := gd.f32_of(env, "ambient_light_energy", 1)
	sky_share := gd.f32_of(env, "ambient_light_sky_contribution", 1)
	if source != 1 {
		sky_color := linear_color((sky_top + sky_horizon) * 0.5)
		color := linear_color(ambient)
		share := source == 3 ? 1 : source == 2 ? 0 : sky_share
		a := (sky_color * share + color * (1 - share)) * energy
		props := make(jsondoc.Object)
		jsondoc.set(&props, "Color", importer.color_text({a.r, a.g, a.b, 1}))
		importer.add_component(t, o, "Sandbox.AmbientLight", props)
	}
	if gd.bool_of(env, "fog_enabled", false) {
		density := max(gd.f32_of(env, "fog_density", 0.01), 0.0001)
		fog := linear_color(gd.color_of(env, "fog_light_color", {0.518, 0.553, 0.608, 1}))
		props := make(jsondoc.Object)
		jsondoc.set(&props, "Color", importer.color_text({fog.r, fog.g, fog.b, 1}))
		jsondoc.set(&props, "EndDistance", jsondoc.Number(importer.num(inches(3 / density))))
		jsondoc.set(&props, "FalloffExponent", jsondoc.Number("1"))
		jsondoc.set(&props, "Height", jsondoc.Number(importer.num(inches(1000))))
		jsondoc.set(&props, "StartDistance", jsondoc.Number("0"))
		jsondoc.set(&props, "VerticalFalloffExponent", jsondoc.Number("1"))
		importer.add_component(t, o, "Sandbox.GradientFog", props)
	}
	features := [?][2]string{{"glow_enabled", "glow"}, {"ssao_enabled", "SSAO"}, {"ssr_enabled", "SSR"}, {"ssil_enabled", "SSIL"}, {"sdfgi_enabled", "SDFGI"}, {"volumetric_fog_enabled", "volumetric fog"}, {"adjustment_enabled", "colour adjustments"}}
	for f in features {
		if gd.bool_of(env, f[0], false) {
			append(&c.out.notes, fmt.aprintf("%s: %s is left out (s&box's post-processing is on the camera)", here, f[1]))
		}
	}
	if tm := gd.int_of(env, "tonemap_mode", 0); tm != 0 {
		names := [?]string{"linear", "Reinhard", "filmic", "ACES", "AgX"}
		append(&c.out.notes, fmt.aprintf("%s: %s tonemapping is left out", here, names[clamp(tm, 0, len(names) - 1)]))
	}
}
