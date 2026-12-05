package unity

import "core:strconv"
import "core:strings"

// What a .meta file says about its asset: its guid, which importer made it,
// and for a model the settings the conversion follows (scale, the objects'
// file ids, clip ranges, the humanoid mapping, material search). Read as
// AssetRipper and Unity's own importers keep them, both the old layout
// (fileIDToRecycleName, Unity 5 to 2018) and the newer one
// (internalIDToNameTable).

Importer :: enum u8 {
	Other,
	Model,
	Texture,
	Native,
	Prefab,
	Default,
	Audio,
	Shader,
	Script,
	Folder,
}

// A sub-object an importer makes, by class and name (a model's meshes,
// transforms, clips).
Sub_Object :: struct {
	file_id:  i64,
	class_id: int,
	name:     string,
}

// A clip cut from a model's take (ModelImporterClipAnimation).
Clip_Cut :: struct {
	name:        string,
	take:        string,
	first_frame: f32,
	last_frame:  f32,
	loop:        bool,
	mirror:      bool,
	// Root Transform Rotation's offset: degrees about Unity's up (left
	// handed, so clockwise seen from above).
	orientation_offset: f32,
	// Root Transform Rotation and Position (XZ): baked into the pose
	// (loopBlendOrientation) and based upon the original root rather than
	// the body (keepOriginal...).
	bake_rotation:     bool,
	original_rotation: bool,
	original_place:    bool,
	// File id of the AnimationClip this cut becomes (newer metas give it).
	file_id:     i64,
}

// A human bone a model's avatar maps (HumanDescription.human).
Human_Bone :: struct {
	bone:  string,
	human: string,
}

// A transform of HumanDescription.skeleton: the pose the avatar was made in.
Human_Skeleton_Bone :: struct {
	name:     string,
	parent:   string,
	position: [3]f32,
	rotation: [4]f32,
	scale:    [3]f32,
}

// A material the importer was told to use in place of one the file has
// (externalObjects), by the file's material name.
Material_Remap :: struct {
	name:     string,
	material: Ref,
}

Animation_Type :: enum u8 {
	None     = 0,
	Legacy   = 1,
	Generic  = 2,
	Humanoid = 3,
}

Model_Meta :: struct {
	global_scale:     f32,
	use_file_scale:   bool,
	import_materials: bool,
	// 0 by texture name, 1 model-material, 2 by material name... as
	// ModelImporterMaterialName; search 0 local, 1 recursive up, 2 everywhere.
	material_name:    int,
	material_search:  int,
	remaps:           []Material_Remap,
	objects:          []Sub_Object,
	clips:            []Clip_Cut,
	animation_type:   Animation_Type,
	import_animation: bool,
	human:            []Human_Bone,
	human_skeleton:   []Human_Skeleton_Bone,
	// The avatar is copied from another model (copyAvatar + sourceAvatar).
	source_avatar:    Ref,
	add_colliders:    bool,
	lod_screen:       []f32,
}

Texture_Settings :: struct {
	normal_map: bool,
	srgb:       bool,
	sprite:     bool,
	max_size:   int,
}

Meta :: struct {
	guid:     string,
	importer: Importer,
	model:    Model_Meta,
	texture:  Texture_Settings,
	// Folders have a .meta too.
	folder:   bool,
}

read_meta :: proc(text: string, allocator := context.allocator) -> (meta: Meta) {
	context.allocator = allocator
	root := read_yaml_plain(text)
	meta.guid = strings.clone(text_of(root, "guid"))
	meta.folder = bool_of(root, "folderAsset")
	for key, i in root.keys {
		body := root.items[i]
		switch key {
		case "ModelImporter":
			meta.importer = .Model
			meta.model = read_model_meta(body)
		case "TextureImporter", "IHVImageFormatImporter":
			meta.importer = .Texture
			meta.texture = {
				normal_map = int_of(body, "textureType") == 1 || int_of(get(body, "mipmaps"), "normalMap", 0) == 1,
				srgb       = int_of(body, "sRGBTexture", 1) != 0,
				sprite     = int_of(body, "textureType") == 8,
				max_size   = int_of(body, "maxTextureSize", 2048),
			}
		case "NativeFormatImporter":
			meta.importer = .Native
		case "PrefabImporter":
			meta.importer = .Prefab
		case "DefaultImporter":
			meta.importer = meta.folder ? .Folder : .Default
		case "AudioImporter":
			meta.importer = .Audio
		case "ShaderImporter", "ShaderGraphImporter", "ScriptedImporter":
			meta.importer = .Shader
		case "MonoImporter", "PluginImporter":
			meta.importer = .Script
		}
	}
	return
}

@(private = "file")
read_model_meta :: proc(body: ^Node) -> (m: Model_Meta) {
	meshes := get(body, "meshes")
	m.global_scale = f32_of(meshes, "globalScale", 1)
	m.use_file_scale = bool_of(meshes, "useFileScale", true)
	m.add_colliders = bool_of(meshes, "addColliders")
	screens := make([dynamic]f32)
	for s in items_of(meshes, "lODScreenPercentages") {
		append(&screens, as_f32(s))
	}
	m.lod_screen = screens[:]

	materials := get(body, "materials")
	m.import_materials = bool_of(materials, "importMaterials", true) || int_of(materials, "materialImportMode", 1) != 0
	m.material_name = int_of(materials, "materialName")
	m.material_search = int_of(materials, "materialSearch", 1)
	remaps := make([dynamic]Material_Remap)
	for item in items_of(body, "externalObjects") {
		first := get(item, "first")
		if strings.has_suffix(text_of(first, "type"), "Material") {
			append(&remaps, Material_Remap{strings.clone(text_of(first, "name")), ref_clone(ref_of(item, "second"))})
		}
	}
	m.remaps = remaps[:]

	objects := make([dynamic]Sub_Object)
	// fileIDToRecycleName: {100000: name}; the class is the id's leading digits.
	if table := get(body, "fileIDToRecycleName"); table != nil && table.kind == .Map {
		for key, i in table.keys {
			id, ok := strconv.parse_i64(key)
			if ok {
				append(&objects, Sub_Object{id, int(id / 100000), strings.clone(as_text(table.items[i]))})
			}
		}
	}
	// internalIDToNameTable: - first: {74: 1827226128182048838} second: Take
	for item in items_of(body, "internalIDToNameTable") {
		first := get(item, "first")
		if first == nil || first.kind != .Map || len(first.keys) == 0 {
			continue
		}
		class, _ := strconv.parse_int(first.keys[0])
		append(&objects, Sub_Object{as_i64(first.items[0]), class, strings.clone(text_of(item, "second"))})
	}
	m.objects = objects[:]

	animations := get(body, "animations")
	clips := make([dynamic]Clip_Cut)
	for c in items_of(animations, "clipAnimations") {
		append(&clips, Clip_Cut{
			name        = strings.clone(text_of(c, "name")),
			take        = strings.clone(text_of(c, "takeName")),
			first_frame = f32_of(c, "firstFrame"),
			last_frame  = f32_of(c, "lastFrame"),
			loop        = bool_of(c, "loopTime") || bool_of(c, "loop"),
			mirror      = bool_of(c, "mirror"),
			orientation_offset = f32_of(c, "orientationOffsetY"),
			bake_rotation      = bool_of(c, "loopBlendOrientation"),
			original_rotation  = bool_of(c, "keepOriginalOrientation"),
			original_place     = bool_of(c, "keepOriginalPositionXZ"),
			file_id     = as_i64(get(c, "internalID")),
		})
	}
	m.clips = clips[:]
	m.animation_type = Animation_Type(clamp(int_of(body, "animationType", 2), 0, 3))
	m.import_animation = bool_of(body, "importAnimation", true)

	human := get(body, "humanDescription")
	bones := make([dynamic]Human_Bone)
	for h in items_of(human, "human") {
		append(&bones, Human_Bone{strings.clone(text_of(h, "boneName")), strings.clone(text_of(h, "humanName"))})
	}
	m.human = bones[:]
	skeleton := make([dynamic]Human_Skeleton_Bone)
	for b in items_of(human, "skeleton") {
		append(&skeleton, Human_Skeleton_Bone{
			name     = strings.clone(text_of(b, "name")),
			parent   = strings.clone(text_of(b, "parentName")),
			position = vec3_of(b, "position"),
			rotation = quat_of(b, "rotation"),
			scale    = vec3_of(b, "scale", {1, 1, 1}),
		})
	}
	m.human_skeleton = skeleton[:]
	if bool_of(body, "copyAvatar") {
		m.source_avatar = ref_clone(ref_of(body, "sourceAvatar"))
	}
	return
}

@(private = "file")
as_text :: proc(n: ^Node) -> string {
	return n != nil && n.kind == .Scalar ? n.text : ""
}

ref_clone :: proc(r: Ref) -> Ref {
	return {r.file_id, strings.clone(r.guid), r.type}
}

// The sub-object of a class by name, or 0.
sub_object_id :: proc(m: Model_Meta, class_id: int, name: string) -> i64 {
	for o in m.objects {
		if o.class_id == class_id && o.name == name {
			return o.file_id
		}
	}
	return 0
}

// A sub-object's name by file id, "" when the table has none.
sub_object_name :: proc(m: Model_Meta, file_id: i64) -> (name: string, class_id: int, found: bool) {
	for o in m.objects {
		if o.file_id == file_id {
			return o.name, o.class_id, true
		}
	}
	return
}

// Unity's class ids for the objects a conversion reads.
CLASS_GAME_OBJECT :: 1
CLASS_TRANSFORM :: 4
CLASS_CAMERA :: 20
CLASS_MATERIAL :: 21
CLASS_MESH_RENDERER :: 23
CLASS_TEXTURE2D :: 28
CLASS_MESH_FILTER :: 33
CLASS_MESH :: 43
CLASS_RIGIDBODY :: 54
CLASS_MESH_COLLIDER :: 64
CLASS_BOX_COLLIDER :: 65
CLASS_ANIMATION_CLIP :: 74
CLASS_ANIMATOR :: 95
CLASS_LIGHT :: 108
CLASS_ANIMATION :: 111
CLASS_MONO_BEHAVIOUR :: 114
CLASS_MONO_SCRIPT :: 115
CLASS_SKINNED_MESH_RENDERER :: 137
CLASS_SPHERE_COLLIDER :: 135
CLASS_CAPSULE_COLLIDER :: 136
CLASS_TERRAIN :: 218
CLASS_LOD_GROUP :: 205
CLASS_RECT_TRANSFORM :: 224
CLASS_PREFAB_INSTANCE :: 1001
CLASS_AVATAR :: 90
CLASS_TERRAIN_COLLIDER :: 154
CLASS_AUDIO_SOURCE :: 82
CLASS_PARTICLE_SYSTEM :: 198
CLASS_RENDER_SETTINGS :: 104

// The class name Unity gives an id, for a report; "" when unknown.
class_name :: proc(id: int) -> string {
	switch id {
	case 1:
		return "GameObject"
	case 4:
		return "Transform"
	case 20:
		return "Camera"
	case 23:
		return "MeshRenderer"
	case 33:
		return "MeshFilter"
	case 54:
		return "Rigidbody"
	case 64:
		return "MeshCollider"
	case 65:
		return "BoxCollider"
	case 82:
		return "AudioSource"
	case 81:
		return "AudioListener"
	case 95:
		return "Animator"
	case 96:
		return "TrailRenderer"
	case 102:
		return "TextMesh"
	case 108:
		return "Light"
	case 111:
		return "Animation"
	case 114:
		return "MonoBehaviour"
	case 120:
		return "LineRenderer"
	case 124:
		return "Behaviour"
	case 135:
		return "SphereCollider"
	case 136:
		return "CapsuleCollider"
	case 137:
		return "SkinnedMeshRenderer"
	case 143:
		return "CharacterController"
	case 146:
		return "WheelCollider"
	case 153:
		return "ConfigurableJoint"
	case 154:
		return "TerrainCollider"
	case 195:
		return "NavMeshAgent"
	case 198:
		return "ParticleSystem"
	case 199:
		return "ParticleSystemRenderer"
	case 205:
		return "LODGroup"
	case 212:
		return "SpriteRenderer"
	case 215:
		return "ReflectionProbe"
	case 218:
		return "Terrain"
	case 220:
		return "LightProbeGroup"
	case 222:
		return "CanvasRenderer"
	case 223:
		return "Canvas"
	case 224:
		return "RectTransform"
	case 225:
		return "CanvasGroup"
	case 258:
		return "LightProbeProxyVolume"
	case 1001:
		return "PrefabInstance"
	}
	return ""
}
