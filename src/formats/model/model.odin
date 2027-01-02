// The data every model and animation reader gives back: a skeleton, textured
// meshes and clips. A leaf package, so the readers and the retargeter's rules
// share these types without copying between them.
package model

import "core:math"
import "core:math/linalg"

// The axis a file treats as up. Readers keep a skeleton in its file's frame.
Up_Axis :: enum u8 {
	Y,
	Z,
	X,
}

// A bone's pose relative to its parent.
Transform :: struct {
	translation: [3]f32,
	rotation:    quaternion128,
	scale:       [3]f32,
}

TRANSFORM_IDENTITY :: Transform {
	rotation = 1,
	scale    = {1, 1, 1},
}

Bone :: struct {
	name:   string,
	// The parent's index, always before the bone's own; -1 for a root.
	parent: int,
	// The rest (bind) pose, local to the parent. A skinned mesh is in this pose.
	rest:   Transform,
	// Not a bone in its file, only what bones hang from (an armature).
	holder: bool,
}

Skeleton :: struct {
	bones:       []Bone,
	up_axis:     Up_Axis,
	// The way a file says its front is, when it is not the usual one for its
	// up axis (+Z, or -Y for Z up); else 0.
	front:       [3]f32,
	// How long one unit is in metres: 0.01 for centimetres, 0.0254 for s&box's
	// inches; 0 when the file does not say.
	unit_meters: f32,
	// The file states unit_meters itself (an FBX's GlobalSettings) or its
	// format fixes it (MDL inches, MMD); false when it is a convention files
	// break (glTF's metres) or a guess.
	unit_stated: bool,
}

// Dense deformation anchors (e.g. ActionMeshV2) are a point cloud, not
// articulated limbs. FBX may wrap their common parent in an Armature.
deformation_cloud :: proc(skeleton: Skeleton) -> bool {
	bones := skeleton.bones
	if len(bones) < 64 {return false}
	parent := bones[len(bones)-1].parent
	if parent < 0 || parent > 1 {return false}
	for bone in bones[parent+1:] {
		if bone.parent != parent {return false}
	}
	return true
}

// An image decoded to RGBA8, rows top-down.
Image :: struct {
	name:   string,
	width:  int,
	height: int,
	pixels: []u8,
}

// How a material's alpha (its texture's alpha times base_color.a) is used.
Alpha_Mode :: enum u8 {
	Opaque,
	// Cut out where alpha is under alpha_cutoff (leaves, lashes, hair cards).
	Mask,
	// Blended over what is behind it (glass, overlays, hair edges).
	Blend,
	// The file does not say (FBX): the texture's alpha decides once decoded,
	// opaque without one, cut out when it is mostly 0 or 1, blended otherwise.
	Auto,
}

Material :: struct {
	name:         string,
	// Linear RGBA, 0..1; multiplies the texture.
	base_color:   [4]f32,
	// Constant metallic and roughness values when no map supplies them.
	metal_rough:  Maybe([2]f32),
	// Index in the images (a reader's Scene.textures); -1 for none.
	texture:      int,
	alpha:        Alpha_Mode,
	alpha_cutoff: f32,
	// Both faces are seen; a single-sided material hides its back faces.
	double_sided: bool,
	// Its place in the file, from 1: names need not be there or be the only
	// one. 0 where the reader says none.
	id:           int,
}

// A run of a mesh's triangles drawn with one material.
Mesh_Part :: struct {
	// Into Mesh.indices.
	first:    int,
	count:    int,
	material: int,
}

// A triangle mesh in the skeleton's rest pose, in its model space and units.
Mesh :: struct {
	name:      string,
	positions: [][3]f32,
	// Empty when the file has none.
	normals:   [][3]f32,
	// Empty when the file has none; v grows downwards, as image rows do.
	uvs:       [][2]f32,
	// Further channels in order, starting at TEXCOORD1.
	extra_uvs: [][][2]f32,
	// Linear RGBA per vertex; empty when the file has none.
	colors:    [][4]f32,
	// Bone indices and weights per vertex; empty for a mesh that is not skinned.
	joints:    [][4]u16,
	weights:   [][4]f32,
	indices:   []u32,
	parts:     []Mesh_Part,
	// Where each vertex would be if its strongest bone alone carried it from
	// the file's bind pose to the rest (positions blend all its bones); empty
	// when the file's bind pose is the rest. Far from positions means the
	// blend deforms the mesh at rest.
	bind_positions: [][3]f32,
	// Morph targets (blend shapes, delta states): one delta per vertex each,
	// in the same space and units as positions.
	morphs:         []Morph,
}

// A morph target: how far each vertex of its mesh moves at full weight.
Morph :: struct {
	name:          string,
	deltas:        [][3]f32,
	// How each vertex's normal turns at full weight; empty when not known.
	normal_deltas: [][3]f32,
}

// A named face pose a file builds from morph targets at weights (VRM's
// expressions and blend shape groups).
Expression :: struct {
	name:  string,
	binds: []Expression_Bind,
}

// A morph of a mesh (indices into Scene.meshes and that mesh's morphs) and
// its weight, 0..1.
Expression_Bind :: struct {
	mesh:   int,
	morph:  int,
	weight: f32,
}

// An animation a file holds, before its keys are read.
Clip_Info :: struct {
	name:   string,
	// 0 when it is only known once the clip is loaded.
	frames: int,
	fps:    f32,
	// The frame (at fps) the take starts at in the file's timeline, where
	// Unity's clip cuts count from.
	start:  f32,
}

// A clip's local bone poses, one frame after another: the pose of bone b at
// frame f is at f*bone_count + b. Bones the clip does not move hold their rest.
Clip :: struct {
	name:         string,
	fps:          f32,
	frames:       int,
	bone_count:   int,
	translations: [][3]f32,
	rotations:    []quaternion128,
	scales:       [][3]f32,
	// The morphs the clip moves; empty where a reader does not take them.
	morphs:       []Morph_Track,
	// Copied onto the body it was made on: it stands and ends as it was made.
	copied:       bool,
}

// A morph's weight in every frame of a clip, by its mesh and place there.
Morph_Track :: struct {
	mesh, morph: int,
	weights:     []f32,
}

// A texture a material uses, before it is decoded: a path as the file wrote it
// (relative to the file, or absolute), or the bytes the file embeds, or pixels
// already made (an eye shader's iris). Its alpha may come from a second
// image's brightness (an s&box material's translucency); a source with only
// that is white.
Texture_Source :: struct {
	path:       string,
	data:       []byte,
	alpha_path: string,
	image:      Image,
}

// Everything a reader takes from one file.
Scene :: struct {
	skeleton:  Skeleton,
	meshes:    []Mesh,
	materials: []Material,
	textures:  []Texture_Source,
	clips:     []Clip_Info,
	// VRM files: face poses made of the meshes' morphs; empty otherwise.
	expressions: []Expression,
}

// parent * child: child's pose carried into the parent's space.
transform_mul :: proc(parent, child: Transform) -> Transform {
	return {
		translation = parent.translation + rotate(parent.rotation, parent.scale * child.translation),
		rotation = parent.rotation * child.rotation,
		scale = parent.scale * child.scale,
	}
}

// The pose that undoes t, exact for uniform scale.
transform_inverse :: proc(t: Transform) -> Transform {
	inverse_rotation := conj(t.rotation)
	inverse_scale := [3]f32{safe_inverse(t.scale.x), safe_inverse(t.scale.y), safe_inverse(t.scale.z)}
	return {translation = -(inverse_scale * rotate(inverse_rotation, t.translation)), rotation = inverse_rotation, scale = inverse_scale}
}

// Where world is under parent, both of them in model space: what transform_mul
// puts together, for any scale.
transform_under :: proc(parent, world: Transform) -> Transform {
	back := conj(parent.rotation)
	shrink := [3]f32{safe_inverse(parent.scale.x), safe_inverse(parent.scale.y), safe_inverse(parent.scale.z)}
	return {
		translation = shrink * rotate(back, world.translation - parent.translation),
		rotation = back * world.rotation,
		scale = shrink * world.scale,
	}
}

transform_point :: proc(t: Transform, p: [3]f32) -> [3]f32 {
	return t.translation + rotate(t.rotation, t.scale * p)
}

rotate :: proc(q: quaternion128, v: [3]f32) -> [3]f32 {
	return linalg.quaternion128_mul_vector3(q, v)
}

// Model-space rest transforms of every bone; parents come before children.
rest_world :: proc(skeleton: Skeleton, out: []Transform) {
	for bone, i in skeleton.bones {
		out[i] = bone.parent < 0 ? bone.rest : transform_mul(out[bone.parent], bone.rest)
	}
}

// A 4x4 matrix as a pose, dropping shear and fixing a mirrored basis so the
// rotation stays proper.
transform_from_matrix :: proc(m: matrix[4, 4]f32) -> Transform {
	cx := [3]f32{m[0, 0], m[1, 0], m[2, 0]}
	cy := [3]f32{m[0, 1], m[1, 1], m[2, 1]}
	cz := [3]f32{m[0, 2], m[1, 2], m[2, 2]}
	scale := [3]f32{linalg.length(cx), linalg.length(cy), linalg.length(cz)}
	nx := normalize_or(cx, {1, 0, 0})
	ny := normalize_or(cy, {0, 1, 0})
	nz := normalize_or(cz, {0, 0, 1})
	if linalg.dot(linalg.cross(nx, ny), nz) < 0 {
		nz = -nz
		scale.z = -scale.z
	}
	basis := matrix[3, 3]f32{
		nx.x, ny.x, nz.x,
		nx.y, ny.y, nz.y,
		nx.z, ny.z, nz.z,
	}
	return {translation = {m[0, 3], m[1, 3], m[2, 3]}, rotation = linalg.normalize(linalg.quaternion_from_matrix3_f32(basis)), scale = scale}
}

transform_to_matrix :: proc(t: Transform) -> matrix[4, 4]f32 {
	r := linalg.matrix3_from_quaternion_f32(t.rotation)
	return {
		r[0, 0] * t.scale.x, r[0, 1] * t.scale.y, r[0, 2] * t.scale.z, t.translation.x,
		r[1, 0] * t.scale.x, r[1, 1] * t.scale.y, r[1, 2] * t.scale.z, t.translation.y,
		r[2, 0] * t.scale.x, r[2, 1] * t.scale.y, r[2, 2] * t.scale.z, t.translation.z,
		0, 0, 0, 1,
	}
}

// Writes a clip's pose at a time in seconds into out (one per bone), blending
// the two frames around it. Times outside the clip hold its ends.
clip_pose :: proc(clip: Clip, seconds: f32, out: []Transform) {
	if clip.frames == 0 || clip.bone_count == 0 {
		return
	}
	position := max(seconds * clip.fps, 0)
	a := min(int(position), clip.frames - 1)
	b := min(a + 1, clip.frames - 1)
	t := clamp(position - f32(a), 0, 1)
	n := min(len(out), clip.bone_count)
	base_a, base_b := a * clip.bone_count, b * clip.bone_count
	for i in 0 ..< n {
		ra, rb := clip.rotations[base_a + i], clip.rotations[base_b + i]
		// The short way round.
		if ra.x * rb.x + ra.y * rb.y + ra.z * rb.z + ra.w * rb.w < 0 {
			rb = -rb
		}
		out[i] = {
			translation = math.lerp(clip.translations[base_a + i], clip.translations[base_b + i], t),
			rotation = linalg.normalize(ra + (rb - ra) * quaternion128(t)),
			scale = math.lerp(clip.scales[base_a + i], clip.scales[base_b + i], t),
		}
	}
}

// Bone index by name, the exact one first, or -1.
find_bone :: proc(skeleton: Skeleton, name: string) -> int {
	for bone, i in skeleton.bones {
		if bone.name == name {
			return i
		}
	}
	for bone, i in skeleton.bones {
		if same_bone_name(bone.name, name) {
			return i
		}
	}
	return -1
}

// Whether two files mean the same bone: s&box takes no colon in a name, so the
// "mixamorig:Hips" of a clip is the "mixamorig_Hips" of the model made of it.
same_bone_name :: proc(a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		x, y := a[i], b[i]
		if x != y && !(x == ':' && y == '_' || x == '_' && y == ':') {
			return false
		}
	}
	return true
}

@(private)
normalize_or :: proc(v, fallback: [3]f32) -> [3]f32 {
	length := linalg.length(v)
	return length > 1e-12 ? v / length : fallback
}

@(private)
safe_inverse :: proc(x: f32) -> f32 {
	return abs(x) > 1e-12 ? 1 / x : 0
}
