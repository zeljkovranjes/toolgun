package importer

import "core:fmt"
import "core:hash"
import "core:math"
import "core:strings"

import "../../jsondoc"

// An s&box GameObject tree on its way to a .prefab or a .scene: transforms
// in s&box's space (Z up, X forward, inches), components by type with their
// properties as the editor writes them. Ids are made from a seed and each
// object's place, so importing the same source again writes the same file.

Component :: struct {
	// Sandbox.ModelRenderer, Sandbox.PointLight, ...
	type:  string,
	props: jsondoc.Object,
}

Scene_Object :: struct {
	name:       string,
	position:   [3]f32,
	rotation:   quaternion128,
	scale:      [3]f32,
	enabled:    bool,
	tags:       string,
	parent:     int,
	children:   [dynamic]int,
	components: [dynamic]Component,
}

Scene_Tree :: struct {
	objects: [dynamic]Scene_Object,
	roots:   [dynamic]int,
}

add_object :: proc(t: ^Scene_Tree, name: string, parent: int) -> int {
	index := len(t.objects)
	append(&t.objects, Scene_Object{name = name, rotation = 1, scale = {1, 1, 1}, enabled = true, parent = parent})
	if parent >= 0 {
		append(&t.objects[parent].children, index)
	} else {
		append(&t.roots, index)
	}
	return index
}

add_component :: proc(t: ^Scene_Tree, object: int, type: string, props: jsondoc.Object) {
	append(&t.objects[object].components, Component{type, props})
}

// A GUID-shaped id from a seed and a path.
make_guid :: proc(seed, path: string, allocator := context.allocator) -> string {
	a := hash.fnv64a(transmute([]byte)seed)
	b := hash.fnv64a(transmute([]byte)seed, 0x84222325cbf29ce4)
	a = hash.fnv64a(transmute([]byte)path, a ~ 0x9e3779b97f4a7c15)
	b = hash.fnv64a(transmute([]byte)path, b)
	return fmt.aprintf("%08x-%04x-%04x-%04x-%012x", u32(a >> 32), u16(a >> 16), u16(a), u16(b >> 48), b & 0xffff_ffff_ffff, allocator = allocator)
}

num :: proc(v: f32) -> string {
	if math.is_nan(v) || math.is_inf(v) {
		return "0"
	}
	return fmt.tprintf("%.6g", abs(v) < 1e-7 ? 0 : v)
}

vec3_text :: proc(v: [3]f32) -> string {
	return strings.concatenate({num(v.x), ",", num(v.y), ",", num(v.z)}, context.temp_allocator)
}

quat_text :: proc(q: quaternion128) -> string {
	return strings.concatenate({num(q.x), ",", num(q.y), ",", num(q.z), ",", num(q.w)}, context.temp_allocator)
}

color_text :: proc(c: [4]f32) -> string {
	return strings.concatenate({num(c.r), ",", num(c.g), ",", num(c.b), ",", num(c.a)}, context.temp_allocator)
}

@(private = "file")
object_json :: proc(t: ^Scene_Tree, index: int, seed, path: string) -> jsondoc.Object {
	o := t.objects[index]
	here := fmt.tprintf("%s/%d:%s", path, index, o.name)
	out := make(jsondoc.Object)
	jsondoc.set(&out, "__guid", make_guid(seed, here, context.temp_allocator))
	jsondoc.set(&out, "__version", jsondoc.Number("2"))
	jsondoc.set(&out, "Flags", jsondoc.Number("0"))
	jsondoc.set(&out, "Name", o.name)
	jsondoc.set(&out, "Position", vec3_text(o.position))
	jsondoc.set(&out, "Rotation", quat_text(o.rotation))
	jsondoc.set(&out, "Scale", vec3_text(o.scale))
	jsondoc.set(&out, "Tags", o.tags)
	jsondoc.set(&out, "Enabled", o.enabled)
	jsondoc.set(&out, "NetworkMode", jsondoc.Number("2"))
	jsondoc.set(&out, "NetworkFlags", jsondoc.Number("0"))
	jsondoc.set(&out, "NetworkOrphaned", jsondoc.Number("0"))
	jsondoc.set(&out, "NetworkTransmit", true)
	jsondoc.set(&out, "OwnerTransfer", jsondoc.Number("1"))
	components := make(jsondoc.Array)
	for c, k in o.components {
		comp := make(jsondoc.Object)
		jsondoc.set(&comp, "__type", c.type)
		jsondoc.set(&comp, "__guid", make_guid(seed, fmt.tprintf("%s#%d", here, k), context.temp_allocator))
		jsondoc.set(&comp, "__enabled", true)
		jsondoc.set(&comp, "Flags", jsondoc.Number("0"))
		for m in c.props {
			jsondoc.set(&comp, m.key, m.value)
		}
		append(&components, comp)
	}
	jsondoc.set(&out, "Components", components)
	children := make(jsondoc.Array)
	for c in o.children {
		append(&children, object_json(t, c, seed, here))
	}
	jsondoc.set(&out, "Children", children)
	return out
}

write_prefab :: proc(t: ^Scene_Tree, root: int, seed: string, allocator := context.allocator) -> string {
	r := object_json(t, root, seed, "")
	jsondoc.set(&r, "__variables", make(jsondoc.Array))
	doc := make(jsondoc.Object)
	jsondoc.set(&doc, "RootObject", r)
	jsondoc.set(&doc, "ResourceVersion", jsondoc.Number("2"))
	jsondoc.set(&doc, "ShowInMenu", false)
	jsondoc.set(&doc, "MenuPath", nil)
	jsondoc.set(&doc, "MenuIcon", nil)
	jsondoc.set(&doc, "DontBreakAsTemplate", false)
	jsondoc.set(&doc, "__references", make(jsondoc.Array))
	jsondoc.set(&doc, "__version", jsondoc.Number("2"))
	return jsondoc.to_string(doc, allocator)
}

write_scene :: proc(t: ^Scene_Tree, seed, title: string, allocator := context.allocator) -> string {
	doc := make(jsondoc.Object)
	jsondoc.set(&doc, "__guid", make_guid(seed, "scene", context.temp_allocator))
	objects := make(jsondoc.Array)
	for r in t.roots {
		append(&objects, object_json(t, r, seed, ""))
	}
	jsondoc.set(&doc, "GameObjects", objects)
	props := make(jsondoc.Object)
	jsondoc.set(&props, "NetworkInterpolation", true)
	jsondoc.set(&props, "TimeScale", jsondoc.Number("1"))
	jsondoc.set(&props, "WantsSystemScene", true)
	jsondoc.set(&props, "Metadata", make(jsondoc.Object))
	jsondoc.set(&doc, "SceneProperties", props)
	jsondoc.set(&doc, "ResourceVersion", jsondoc.Number("2"))
	jsondoc.set(&doc, "Title", title)
	jsondoc.set(&doc, "Description", string(""))
	jsondoc.set(&doc, "__references", make(jsondoc.Array))
	jsondoc.set(&doc, "__version", jsondoc.Number("2"))
	return jsondoc.to_string(doc, allocator)
}

// ---- components as s&box writes them -------------------------------------------------------

model_renderer :: proc(model: string, tint := [4]f32{1, 1, 1, 1}, material_override := "", cast_shadows := true) -> (string, jsondoc.Object) {
	c := make(jsondoc.Object)
	jsondoc.set(&c, "BodyGroups", jsondoc.Number("18446744073709551615"))
	jsondoc.set(&c, "CreateAttachments", false)
	jsondoc.set(&c, "MaterialGroup", nil)
	jsondoc.set(&c, "MaterialOverride", material_override != "" ? jsondoc.Value(material_override) : nil)
	jsondoc.set(&c, "Model", model)
	render := make(jsondoc.Object)
	jsondoc.set(&render, "GameLayer", true)
	jsondoc.set(&render, "OverlayLayer", false)
	jsondoc.set(&render, "BloomLayer", false)
	jsondoc.set(&render, "AfterUILayer", false)
	jsondoc.set(&c, "RenderOptions", render)
	jsondoc.set(&c, "RenderType", string(cast_shadows ? "On" : "Off"))
	jsondoc.set(&c, "Tint", color_text(tint))
	return "Sandbox.ModelRenderer", c
}

// A skinned renderer playing sequence (looping) when the model has no graph.
skinned_renderer :: proc(model: string, sequence := "", tint := [4]f32{1, 1, 1, 1}) -> (string, jsondoc.Object) {
	c := make(jsondoc.Object)
	jsondoc.set(&c, "BodyGroups", jsondoc.Number("18446744073709551615"))
	jsondoc.set(&c, "BoneMergeTarget", nil)
	jsondoc.set(&c, "CreateAttachments", false)
	jsondoc.set(&c, "CreateBoneObjects", false)
	jsondoc.set(&c, "MaterialGroup", nil)
	jsondoc.set(&c, "MaterialOverride", nil)
	jsondoc.set(&c, "Model", model)
	jsondoc.set(&c, "Morphs", make(jsondoc.Object))
	jsondoc.set(&c, "Parameters", make(jsondoc.Object))
	jsondoc.set(&c, "PlaybackRate", jsondoc.Number("1"))
	render := make(jsondoc.Object)
	jsondoc.set(&render, "GameLayer", true)
	jsondoc.set(&render, "OverlayLayer", false)
	jsondoc.set(&render, "BloomLayer", false)
	jsondoc.set(&render, "AfterUILayer", false)
	jsondoc.set(&c, "RenderOptions", render)
	jsondoc.set(&c, "RenderType", string("On"))
	seq := make(jsondoc.Object)
	jsondoc.set(&seq, "Name", sequence != "" ? jsondoc.Value(sequence) : nil)
	jsondoc.set(&seq, "Looping", true)
	jsondoc.set(&seq, "Blending", false)
	jsondoc.set(&c, "Sequence", seq)
	jsondoc.set(&c, "Tint", color_text(tint))
	jsondoc.set(&c, "UseAnimGraph", false)
	return "Sandbox.SkinnedModelRenderer", c
}

Light_Kind :: enum u8 {
	Point,
	Spot,
	Directional,
}

// color is linear and carries the brightness (s&box's LightColor is HDR);
// radius in inches; cone angles are half angles in degrees.
light :: proc(kind: Light_Kind, color: [3]f32, radius: f32, cone_inner, cone_outer: f32, shadows: bool) -> (string, jsondoc.Object) {
	c := make(jsondoc.Object)
	jsondoc.set(&c, "FogMode", string("Enabled"))
	jsondoc.set(&c, "FogStrength", jsondoc.Number("1"))
	jsondoc.set(&c, "LightColor", color_text({color.r, color.g, color.b, 1}))
	jsondoc.set(&c, "Shadows", shadows)
	switch kind {
	case .Point:
		jsondoc.set(&c, "Attenuation", jsondoc.Number("1"))
		jsondoc.set(&c, "Radius", jsondoc.Number(num(radius)))
		return "Sandbox.PointLight", c
	case .Spot:
		jsondoc.set(&c, "Attenuation", jsondoc.Number("1"))
		jsondoc.set(&c, "Radius", jsondoc.Number(num(radius)))
		jsondoc.set(&c, "ConeInner", jsondoc.Number(num(cone_inner)))
		jsondoc.set(&c, "ConeOuter", jsondoc.Number(num(cone_outer)))
		jsondoc.set(&c, "Cookie", nil)
		return "Sandbox.SpotLight", c
	case .Directional:
		jsondoc.set(&c, "ShadowCascadeCount", jsondoc.Number("4"))
		jsondoc.set(&c, "SkyColor", string("0,0,0,0"))
		return "Sandbox.DirectionalLight", c
	}
	return "", c
}

// fov in degrees along fov_axis ("Vertical" for Unity's); planes in inches.
camera :: proc(fov: f32, vertical: bool, near, far: f32, orthographic: bool, ortho_height: f32, background: [4]f32, main: bool) -> (string, jsondoc.Object) {
	c := make(jsondoc.Object)
	jsondoc.set(&c, "BackgroundColor", color_text(background))
	jsondoc.set(&c, "ClearFlags", string("All"))
	jsondoc.set(&c, "FieldOfView", jsondoc.Number(num(fov)))
	jsondoc.set(&c, "FovAxis", string(vertical ? "Vertical" : "Horizontal"))
	jsondoc.set(&c, "IsMainCamera", main)
	jsondoc.set(&c, "Orthographic", orthographic)
	jsondoc.set(&c, "OrthographicHeight", jsondoc.Number(num(ortho_height)))
	jsondoc.set(&c, "Priority", jsondoc.Number("1"))
	jsondoc.set(&c, "RenderExcludeTags", string(""))
	jsondoc.set(&c, "RenderTags", string(""))
	jsondoc.set(&c, "TargetEye", string("None"))
	jsondoc.set(&c, "Viewport", string("0,0,1,1"))
	jsondoc.set(&c, "ZFar", jsondoc.Number(num(far)))
	jsondoc.set(&c, "ZNear", jsondoc.Number(num(near)))
	return "Sandbox.CameraComponent", c
}

box_collider :: proc(center, size: [3]f32, trigger, static: bool) -> (string, jsondoc.Object) {
	c := make(jsondoc.Object)
	jsondoc.set(&c, "Center", vec3_text(center))
	jsondoc.set(&c, "IsTrigger", trigger)
	jsondoc.set(&c, "Scale", vec3_text(size))
	jsondoc.set(&c, "Static", static)
	return "Sandbox.BoxCollider", c
}

sphere_collider :: proc(center: [3]f32, radius: f32, trigger, static: bool) -> (string, jsondoc.Object) {
	c := make(jsondoc.Object)
	jsondoc.set(&c, "Center", vec3_text(center))
	jsondoc.set(&c, "IsTrigger", trigger)
	jsondoc.set(&c, "Radius", jsondoc.Number(num(radius)))
	jsondoc.set(&c, "Static", static)
	return "Sandbox.SphereCollider", c
}

capsule_collider :: proc(start, end: [3]f32, radius: f32, trigger, static: bool) -> (string, jsondoc.Object) {
	c := make(jsondoc.Object)
	jsondoc.set(&c, "End", vec3_text(end))
	jsondoc.set(&c, "IsTrigger", trigger)
	jsondoc.set(&c, "Radius", jsondoc.Number(num(radius)))
	jsondoc.set(&c, "Start", vec3_text(start))
	jsondoc.set(&c, "Static", static)
	return "Sandbox.CapsuleCollider", c
}

model_collider :: proc(model: string, trigger, static: bool) -> (string, jsondoc.Object) {
	c := make(jsondoc.Object)
	jsondoc.set(&c, "IsTrigger", trigger)
	jsondoc.set(&c, "Model", model)
	jsondoc.set(&c, "Static", static)
	return "Sandbox.ModelCollider", c
}

rigidbody :: proc(mass: f32, gravity: bool, kinematic: bool, linear_damping, angular_damping: f32) -> (string, jsondoc.Object) {
	c := make(jsondoc.Object)
	jsondoc.set(&c, "AngularDamping", jsondoc.Number(num(angular_damping)))
	jsondoc.set(&c, "Gravity", gravity)
	jsondoc.set(&c, "LinearDamping", jsondoc.Number(num(linear_damping)))
	jsondoc.set(&c, "MassOverride", jsondoc.Number(num(mass)))
	jsondoc.set(&c, "MotionEnabled", !kinematic)
	jsondoc.set(&c, "StartAsleep", false)
	return "Sandbox.Rigidbody", c
}
