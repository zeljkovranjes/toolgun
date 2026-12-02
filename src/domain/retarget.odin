// The retargeter's data: skeletons, the canonical humanoid roles any rig maps
// to, presets that name those roles for known rigs, body profiles that describe
// any body plan, and the textured mesh a preview draws.
package domain

// The axis a file treats as up. Readers keep a skeleton in its file's frame, so
// the rules that look for the ground or the trunk need it.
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
}

Skeleton :: struct {
	bones:       []Bone,
	up_axis:     Up_Axis,
	// How long one unit is in metres: 0.01 for centimetres, 0.0254 for s&box's
	// inches; 0 when the file does not say.
	unit_meters: f32,
}

// The canonical humanoid every rig is mapped to. The core roles come first,
// the optional fingers after them (segment 1 is the proximal phalanx).
Role :: enum u8 {
	Hips,
	Spine_1,
	Spine_2,
	Spine_3,
	Neck,
	Head,
	Clavicle_L,
	Upper_Arm_L,
	Forearm_L,
	Hand_L,
	Clavicle_R,
	Upper_Arm_R,
	Forearm_R,
	Hand_R,
	Thigh_L,
	Calf_L,
	Foot_L,
	Toe_L,
	Thigh_R,
	Calf_R,
	Foot_R,
	Toe_R,
	Thumb_1_L,
	Thumb_2_L,
	Thumb_3_L,
	Index_1_L,
	Index_2_L,
	Index_3_L,
	Middle_1_L,
	Middle_2_L,
	Middle_3_L,
	Ring_1_L,
	Ring_2_L,
	Ring_3_L,
	Pinky_1_L,
	Pinky_2_L,
	Pinky_3_L,
	Thumb_1_R,
	Thumb_2_R,
	Thumb_3_R,
	Index_1_R,
	Index_2_R,
	Index_3_R,
	Middle_1_R,
	Middle_2_R,
	Middle_3_R,
	Ring_1_R,
	Ring_2_R,
	Ring_3_R,
	Pinky_1_R,
	Pinky_2_R,
	Pinky_3_R,
}

// The last role every humanoid has; the fingers after it are optional.
LAST_CORE_ROLE :: Role.Toe_R

// Role names as presets and the CLI write them.
ROLE_NAMES := [Role]string {
	.Hips        = "hips",
	.Spine_1     = "spine_1",
	.Spine_2     = "spine_2",
	.Spine_3     = "spine_3",
	.Neck        = "neck",
	.Head        = "head",
	.Clavicle_L  = "clavicle_l",
	.Upper_Arm_L = "upper_arm_l",
	.Forearm_L   = "forearm_l",
	.Hand_L      = "hand_l",
	.Clavicle_R  = "clavicle_r",
	.Upper_Arm_R = "upper_arm_r",
	.Forearm_R   = "forearm_r",
	.Hand_R      = "hand_r",
	.Thigh_L     = "thigh_l",
	.Calf_L      = "calf_l",
	.Foot_L      = "foot_l",
	.Toe_L       = "toe_l",
	.Thigh_R     = "thigh_r",
	.Calf_R      = "calf_r",
	.Foot_R      = "foot_r",
	.Toe_R       = "toe_r",
	.Thumb_1_L   = "thumb_1_l",
	.Thumb_2_L   = "thumb_2_l",
	.Thumb_3_L   = "thumb_3_l",
	.Index_1_L   = "index_1_l",
	.Index_2_L   = "index_2_l",
	.Index_3_L   = "index_3_l",
	.Middle_1_L  = "middle_1_l",
	.Middle_2_L  = "middle_2_l",
	.Middle_3_L  = "middle_3_l",
	.Ring_1_L    = "ring_1_l",
	.Ring_2_L    = "ring_2_l",
	.Ring_3_L    = "ring_3_l",
	.Pinky_1_L   = "pinky_1_l",
	.Pinky_2_L   = "pinky_2_l",
	.Pinky_3_L   = "pinky_3_l",
	.Thumb_1_R   = "thumb_1_r",
	.Thumb_2_R   = "thumb_2_r",
	.Thumb_3_R   = "thumb_3_r",
	.Index_1_R   = "index_1_r",
	.Index_2_R   = "index_2_r",
	.Index_3_R   = "index_3_r",
	.Middle_1_R  = "middle_1_r",
	.Middle_2_R  = "middle_2_r",
	.Middle_3_R  = "middle_3_r",
	.Ring_1_R    = "ring_1_r",
	.Ring_2_R    = "ring_2_r",
	.Ring_3_R    = "ring_3_r",
	.Pinky_1_R   = "pinky_1_r",
	.Pinky_2_R   = "pinky_2_r",
	.Pinky_3_R   = "pinky_3_r",
}

role_is_core :: proc(role: Role) -> bool {
	return role <= LAST_CORE_ROLE
}

role_from_name :: proc(name: string) -> (role: Role, ok: bool) {
	for n, r in ROLE_NAMES {
		if n == name {
			return r, true
		}
	}
	return {}, false
}

// Which bone plays each role, and how sure the mapping is of it.
Bone_Mapping :: struct {
	// Bone indices; -1 where no bone plays the role.
	bones:      [Role]int,
	// 0..1: 1 for a preset's name or a name and structure that agree.
	confidence: [Role]f32,
}

mapping_empty :: proc() -> (mapping: Bone_Mapping) {
	for &bone in mapping.bones {
		bone = -1
	}
	return
}

Rest_Pose :: enum u8 {
	Unknown,
	T,
	A,
}

// Where a rig's root motion lives.
Root_Convention :: enum u8 {
	// The hips are the top bone and carry the motion.
	Hips,
	// A bone above the hips (named in Preset.root_bone) carries it, on the ground.
	Root_Bone,
}

// A bone name a preset gives a role. A preset may list several names per role.
Preset_Bone :: struct {
	name: string,
	role: Role,
}

// A twist bone and the role whose bone it twists with.
Twist_Bone :: struct {
	name: string,
	role: Role,
}

// A known rig: what its bones are called, and how it stands.
Preset :: struct {
	name:        string,
	label:       string,
	// Saved by the user in toolgun's config folder, not shipped.
	user:        bool,
	// Name prefixes the rig puts before every bone, such as mixamorig:, ignored
	// when matching; a trailing # stands for any digits (mixamorig#:).
	prefixes:    []string,
	bones:       []Preset_Bone,
	rest_pose:   Rest_Pose,
	up_axis:     Up_Axis,
	// As in Skeleton; 0 when the rig comes in many sizes.
	unit_meters: f32,
	twist_bones: []Twist_Bone,
	root:        Root_Convention,
	root_bone:   string,
}

// What kind of body a rig has, from its body profile.
Rig_Kind :: enum u8 {
	Other,
	Humanoid,
	Quadruped,
}

Limb_Role :: enum u8 {
	Leg,
	Arm,
	Wing,
	Tail,
	Antenna,
	Other,
}

// When a leg's ground-contact bone counts as planted: its height above the
// ground and its speed, as fractions of the body's height (per second).
Contact_Rule :: struct {
	height: f32,
	speed:  f32,
}

DEFAULT_CONTACT :: Contact_Rule {
	height = 0.05,
	speed  = 0.15,
}

// A collision proxy tied to a bone: centred between the bone and the next one
// in its chain at along (0..1, past the chain's end along its last bone), with
// radius in skeleton units.
Sphere :: struct {
	bone:   int,
	along:  f32,
	radius: f32,
}

// Bones from the one nearest the root to the tip, and the spheres along them.
Chain :: struct {
	bones:   []int,
	spheres: []Sphere,
}

Limb :: struct {
	role:         Limb_Role,
	// Where the limb sits, the same on every rig with this body plan: left,
	// right, front-left, back-right, mid-left, tail, ...
	slot:         string,
	chain:        Chain,
	// The bone that touches the ground; -1 for a limb that is not a leg.
	contact_bone: int,
	contact:      Contact_Rule,
}

// A body plan as data: the trunk, every limb off it, and the frame the rig
// stands in.
Body_Profile :: struct {
	kind:    Rig_Kind,
	// Unit vectors in the skeleton's frame.
	up:      [3]f32,
	forward: [3]f32,
	left:    [3]f32,
	// From the ground to the highest bone, in skeleton units.
	height:  f32,
	// One or more segments, from the hips (or pelvis) to the head.
	trunk:   []Chain,
	limbs:   []Limb,
}

Verdict :: enum u8 {
	Compatible,
	Compatible_With_Losses,
	Incompatible,
}

// Whether a source's motion can go onto a target, and why not all of it can.
Compatibility :: struct {
	verdict:  Verdict,
	reasons:  []string,
	// The limb slots or roles the motion loses or cannot reach.
	affected: []string,
}

// An image decoded to RGBA8, rows top-down.
Image :: struct {
	name:   string,
	width:  int,
	height: int,
	pixels: []u8,
}

Material :: struct {
	name:       string,
	// Linear RGBA, 0..1; multiplies the texture.
	base_color: [4]f32,
	// Index in the images; -1 for none.
	texture:    int,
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
	// Bone indices and weights per vertex; empty for a mesh that is not skinned.
	joints:    [][4]u16,
	weights:   [][4]f32,
	indices:   []u32,
	parts:     []Mesh_Part,
}

// The files the retargeter reads.
Model_Format :: enum u8 {
	FBX,
	GLTF,
	BVH,
	VMDL,
}
