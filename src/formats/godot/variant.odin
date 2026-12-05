// Godot's files: text scenes and resources (.tscn, .tres, project.godot and
// the .import sidecars), binary ones (.scn, .res, .mesh, the imported
// files under .godot/imported or .import), exported packs (.pck, or one
// embedded in an executable), imported textures (.ctex, .stex) and the
// mesh, skeleton and animation data inside them, for Godot 3 and 4. The
// readers follow Godot's own loaders (core/io/resource_format_binary.cpp,
// core/variant/variant_parser.cpp, core/io/file_access_pack.cpp,
// servers/rendering/rendering_server.cpp, scene/resources/mesh.cpp and
// compressed_texture.cpp, and their 3.x counterparts).
package godot

import "core:strconv"
import "core:strings"

// What a value is. Math values (vectors, transforms, colours...) keep
// their numbers in nums with their type's name; packed arrays keep theirs
// flat (a PackedVector3Array is x, y, z, x, y, z...).
Kind :: enum u8 {
	Nil,
	Bool,
	Int,
	Float,
	String,
	// A StringName (&"walk"); text as s.
	Name,
	// A NodePath ("Skeleton3D:hip"); text as s.
	Path,
	Math,
	Array,
	// Keys and values alternate in list.
	Dictionary,
	Bytes,
	Ints,
	Floats,
	Doubles,
	Strings,
	// An external resource by its id (s), or a sub-resource by its id.
	Ext,
	Sub,
	// Object(Class, "property": value, ...): names and values alternate in list.
	Object,
	// Resource("res://path"), an old way to point at a file.
	Resource_Path,
}

Value :: struct {
	kind:  Kind,
	// Math: Vector3, Transform3D...; Object: its class; Packed arrays: the
	// element's type (Vector3 for a PackedVector3Array).
	type:  string,
	i:     i64,
	f:     f64,
	s:     string,
	nums:  []f64,
	f32s:  []f32,
	i32s:  []i32,
	f64s:  []f64,
	bytes: []byte,
	strs:  []string,
	list:  []Value,
}

Prop :: struct {
	name:  string,
	value: Value,
}

// A resource in a file: its class, its id in the file, and the properties
// as saved (defaults are not saved).
Resource :: struct {
	type:  string,
	id:    string,
	props: []Prop,
}

Ext_Resource :: struct {
	id:   string,
	type: string,
	path: string,
	uid:  string,
}

// A node of a packed scene. parent is the index of its parent in the same
// file, -1 for the root; parent_path is set instead when the parent is
// inside an instanced scene ("Model/Skeleton3D").
Node :: struct {
	name:        string,
	type:        string,
	parent:      int,
	parent_path: string,
	// The scene it instances (an Ext or Sub value), Nil for none.
	instance:    Value,
	props:       []Prop,
	groups:      []string,
}

// A Godot file read: its class (PackedScene for a scene), its external and
// internal resources, the main resource's properties and, for a scene, its
// nodes. major is the Godot version that wrote it (3 or 4).
Document :: struct {
	type:      string,
	major:     int,
	ext:       []Ext_Resource,
	subs:      []Resource,
	main:      Resource,
	nodes:     []Node,
	// Instanced scenes whose children were made editable, by node path.
	editable:  []string,
}

// The property's value, or a Nil value.
get :: proc(props: []Prop, name: string) -> (Value, bool) {
	for p in props {
		if p.name == name {
			return p.value, true
		}
	}
	return {}, false
}

// A dictionary's value by a string key.
dict_get :: proc(v: Value, key: string) -> (Value, bool) {
	if v.kind != .Dictionary {
		return {}, false
	}
	for k := 0; k + 1 < len(v.list); k += 2 {
		kv := v.list[k]
		if (kv.kind == .String || kv.kind == .Name) && kv.s == key {
			return v.list[k + 1], true
		}
	}
	return {}, false
}

as_f64 :: proc(v: Value, fallback: f64 = 0) -> f64 {
	#partial switch v.kind {
	case .Int, .Bool:
		return f64(v.i)
	case .Float:
		return v.f
	}
	return fallback
}

as_int :: proc(v: Value, fallback: i64 = 0) -> i64 {
	#partial switch v.kind {
	case .Int, .Bool:
		return v.i
	case .Float:
		return i64(v.f)
	}
	return fallback
}

as_bool :: proc(v: Value, fallback := false) -> bool {
	#partial switch v.kind {
	case .Bool, .Int:
		return v.i != 0
	}
	return fallback
}

as_text :: proc(v: Value) -> string {
	#partial switch v.kind {
	case .String, .Name, .Path, .Resource_Path:
		return v.s
	}
	return ""
}

f32_of :: proc(props: []Prop, name: string, fallback: f32) -> f32 {
	v, ok := get(props, name)
	return ok ? f32(as_f64(v, f64(fallback))) : fallback
}

int_of :: proc(props: []Prop, name: string, fallback: int) -> int {
	v, ok := get(props, name)
	return ok ? int(as_int(v, i64(fallback))) : fallback
}

bool_of :: proc(props: []Prop, name: string, fallback: bool) -> bool {
	v, ok := get(props, name)
	return ok ? as_bool(v, fallback) : fallback
}

text_of :: proc(props: []Prop, name: string) -> string {
	v, _ := get(props, name)
	return as_text(v)
}

// A Vector3 (or Vector3i) value.
vec3 :: proc(v: Value, fallback: [3]f32) -> [3]f32 {
	if v.kind == .Math && len(v.nums) >= 3 {
		return {f32(v.nums[0]), f32(v.nums[1]), f32(v.nums[2])}
	}
	return fallback
}

vec3_of :: proc(props: []Prop, name: string, fallback: [3]f32) -> [3]f32 {
	v, _ := get(props, name)
	return vec3(v, fallback)
}

vec2 :: proc(v: Value, fallback: [2]f32) -> [2]f32 {
	if v.kind == .Math && len(v.nums) >= 2 {
		return {f32(v.nums[0]), f32(v.nums[1])}
	}
	return fallback
}

// A Color value (RGBA, as Godot saves it: sRGB for most colour properties).
color :: proc(v: Value, fallback: [4]f32) -> [4]f32 {
	if v.kind == .Math && len(v.nums) >= 3 {
		return {f32(v.nums[0]), f32(v.nums[1]), f32(v.nums[2]), len(v.nums) >= 4 ? f32(v.nums[3]) : 1}
	}
	return fallback
}

color_of :: proc(props: []Prop, name: string, fallback: [4]f32) -> [4]f32 {
	v, _ := get(props, name)
	return color(v, fallback)
}

// Godot's Transform3D: a basis (rows) and an origin. A point p goes to
// basis * p + origin.
Transform :: struct {
	basis:  matrix[3, 3]f32,
	origin: [3]f32,
}

TRANSFORM_IDENTITY :: Transform {
	basis = 1,
}

// A Transform3D (Transform in 3.x) value: its 12 numbers are the basis
// rows, then the origin; a Basis value has 9.
transform :: proc(v: Value) -> (t: Transform, ok: bool) {
	if v.kind != .Math || len(v.nums) < 9 {
		return TRANSFORM_IDENTITY, false
	}
	n := v.nums
	for r in 0 ..< 3 {
		for c in 0 ..< 3 {
			t.basis[r, c] = f32(n[r * 3 + c])
		}
	}
	if len(n) >= 12 {
		t.origin = {f32(n[9]), f32(n[10]), f32(n[11])}
	}
	return t, true
}

transform_of :: proc(props: []Prop, name: string) -> (Transform, bool) {
	v, has := get(props, name)
	if !has {
		return TRANSFORM_IDENTITY, false
	}
	return transform(v)
}

transform_mul :: proc(a, b: Transform) -> Transform {
	return {basis = a.basis * b.basis, origin = a.basis * b.origin + a.origin}
}

transform_point :: proc(t: Transform, p: [3]f32) -> [3]f32 {
	return t.basis * p + t.origin
}

// The ext or sub resource a value points at: (true, id) for Ext, (false, id) for Sub.
reference :: proc(v: Value) -> (external: bool, id: string, ok: bool) {
	#partial switch v.kind {
	case .Ext:
		return true, v.s, true
	case .Sub:
		return false, v.s, true
	}
	return false, "", false
}

find_ext :: proc(d: ^Document, id: string) -> int {
	for e, i in d.ext {
		if e.id == id {
			return i
		}
	}
	return -1
}

find_sub :: proc(d: ^Document, id: string) -> int {
	for r, i in d.subs {
		if r.id == id {
			return i
		}
	}
	return -1
}

// Godot 3 node and resource classes by their Godot 4 names, so the rest of
// toolgun reads one set (Spatial is Node3D, MeshInstance is MeshInstance3D).
canonical_type :: proc(type: string) -> string {
	switch type {
	case "Spatial":
		return "Node3D"
	case "MeshInstance":
		return "MeshInstance3D"
	case "Skeleton":
		return "Skeleton3D"
	case "Camera", "ClippedCamera", "InterpolatedCamera", "ARVRCamera":
		return "Camera3D"
	case "DirectionalLight":
		return "DirectionalLight3D"
	case "OmniLight":
		return "OmniLight3D"
	case "SpotLight":
		return "SpotLight3D"
	case "CollisionShape":
		return "CollisionShape3D"
	case "CollisionPolygon":
		return "CollisionPolygon3D"
	case "StaticBody":
		return "StaticBody3D"
	case "RigidBody", "RigidDynamicBody3D":
		return "RigidBody3D"
	case "KinematicBody", "KinematicBody3D":
		return "CharacterBody3D"
	case "Area":
		return "Area3D"
	case "Position3D":
		return "Marker3D"
	case "VehicleBody":
		return "VehicleBody3D"
	case "VehicleWheel":
		return "VehicleWheel3D"
	case "Particles":
		return "GPUParticles3D"
	case "CPUParticles":
		return "CPUParticles3D"
	case "BoneAttachment":
		return "BoneAttachment3D"
	case "Sprite3D", "AnimatedSprite3D", "Label3D":
		return type
	case "ReflectionProbe", "GridMap", "WorldEnvironment", "AnimationPlayer", "AnimationTree":
		return type
	case "GIProbe":
		return "VoxelGI"
	case "BakedLightmap":
		return "LightmapGI"
	case "SpatialMaterial":
		return "StandardMaterial3D"
	case "CubeMesh":
		return "BoxMesh"
	case "BoxShape":
		return "BoxShape3D"
	case "SphereShape":
		return "SphereShape3D"
	case "CapsuleShape":
		return "CapsuleShape3D"
	case "CylinderShape":
		return "CylinderShape3D"
	case "ConvexPolygonShape":
		return "ConvexPolygonShape3D"
	case "ConcavePolygonShape":
		return "ConcavePolygonShape3D"
	case "PlaneShape":
		return "WorldBoundaryShape3D"
	case "HeightMapShape":
		return "HeightMapShape3D"
	case "RayShape":
		return "SeparationRayShape3D"
	case "CSGBox", "CSGSphere", "CSGCylinder", "CSGTorus", "CSGMesh", "CSGPolygon", "CSGCombiner":
		return strings.concatenate({type, "3D"})
	case "AudioStreamPlayer3D", "Listener":
		return type
	case "VisibilityNotifier":
		return "VisibleOnScreenNotifier3D"
	case "RemoteTransform":
		return "RemoteTransform3D"
	case "NavigationMeshInstance":
		return "NavigationRegion3D"
	case "Path":
		return "Path3D"
	case "PathFollow":
		return "PathFollow3D"
	case "RayCast":
		return "RayCast3D"
	case "SpringArm":
		return "SpringArm3D"
	case "SoftBody":
		return "SoftBody3D"
	case "Generic6DOFJoint", "HingeJoint", "PinJoint", "SliderJoint", "ConeTwistJoint":
		return strings.concatenate({type, "3D"})
	case "ProceduralSky":
		return "ProceduralSkyMaterial"
	case "PanoramaSky":
		return "PanoramaSkyMaterial"
	case "StreamTexture":
		return "CompressedTexture2D"
	case "Quat":
		return "Quaternion"
	case "Transform":
		return "Transform3D"
	}
	return type
}

// The int a string holds, for ids; -1 when none.
parse_int :: proc(s: string) -> int {
	v, ok := strconv.parse_int(s, 10)
	return ok ? v : -1
}

// A number as text (ids of binary resources, Godot 3's numeric ids).
id_text :: proc(n: int) -> string {
	buffer: [24]byte
	return strings.clone(strconv.write_int(buffer[:], i64(n), 10))
}
