// The rigger's data: an imported character in the canonical space, the body
// and hand landmarks measured on it, rig profiles, the generated rig and its
// validation report. Ported from the humanoid-rigger library
// (Editor/Core/ImportedCharacter.cs, Wizard.cs, RigProfiles, Rigging,
// Validation/RigValidator.cs). Canonical space is X left, Y up, Z forward,
// in centimetres. Roles are the library's strings ("Hand.L", "Index2.R",
// "Reference:arm_upper_L_twist0").
package domain

// The rest pose a character was modelled in (CharacterPose).
Rig_Character_Pose :: enum u8 {
	Auto,
	T_Pose,
	A_Pose_1,
	A_Pose_2,
	Relaxed,
	Unknown,
}

Rig_Mesh_Kind :: enum u8 {
	Body,
	Clothing,
	Hair,
	Shoe,
	Accessory,
}

// The body side a landmark or hand belongs to: L is +X.
Rig_Side :: enum u8 {
	L,
	R,
}

RIG_SIDE_NAMES := [Rig_Side]string {
	.L = "L",
	.R = "R",
}

// One mesh of the character (MeshPart). Triangle-corner channels keep seams
// and hard edges without changing the control points or connectivity the
// solvers use; each is empty or has one entry per triangle corner.
Rig_Mesh_Part :: struct {
	name:               string,
	vertices:           [][3]f32,
	triangles:          []i32,
	kind:               Rig_Mesh_Kind,
	corner_normals:     [][3]f32,
	// Lower-left origin (v up); native rendering and DMX invert v.
	corner_uvs:         [][2]f32,
	corner_colors:      [][4]f32,
	// Index into Rig_Character.materials per triangle, -1 for none; empty
	// when the mesh has no materials.
	triangle_materials: []i32,
}

// A bone the source file already had (SourceBone), canonical space.
Rig_Source_Bone :: struct {
	name:     string,
	parent:   int,
	position: [3]f32,
}

// Authored glTF specular/glossiness inputs (SpecularGlossinessMaterial).
Rig_Spec_Gloss_Material :: struct {
	diffuse_factor:              [4]f32,
	specular_factor:             [3]f32,
	glossiness_factor:           f32,
	diffuse_texture:             string,
	specular_glossiness_texture: string,
}

RIG_SPEC_GLOSS_DEFAULT :: Rig_Spec_Gloss_Material {
	diffuse_factor    = {1, 1, 1, 1},
	specular_factor   = {1, 1, 1},
	glossiness_factor = 1,
}

// A source material (SourceMaterial). Empty texture strings mean none;
// textures are paths relative to the source file, or keys of
// Rig_Character.embedded_textures.
Rig_Source_Material :: struct {
	name:                       string,
	color_texture:              string,
	color_factor:               Maybe([3]f32),
	vertex_colors:              bool,
	authored_pbr:               bool,
	specular_glossiness:        Maybe(Rig_Spec_Gloss_Material),
	unlit:                      bool,
	metallic_roughness_texture: string,
	metallic_factor:            f32,
	roughness_factor:           f32,
	opacity_factor:             f32,
	emissive_factor:            [3]f32,
	authored_emission:          bool,
	emissive_strength:          f32,
	normal_texture:             string,
	normal_scale:               f32,
	roughness_texture:          string,
	metalness_texture:          string,
	occlusion_texture:          string,
	occlusion_strength:         f32,
	emissive_texture:           string,
	opacity_texture:            string,
	alpha_test:                 bool,
	translucent:                bool,
	double_sided:               bool,
	alpha_cutoff:               f32,
}

RIG_SOURCE_MATERIAL_DEFAULT :: Rig_Source_Material {
	metallic_factor    = 1,
	roughness_factor   = 1,
	opacity_factor     = 1,
	emissive_factor    = {1, 1, 1},
	emissive_strength  = 1,
	normal_scale       = 1,
	occlusion_strength = 1,
	alpha_cutoff       = 0.5,
}

// A texture the file embeds, by the name materials use for it (compared
// without case).
Rig_Embedded_Texture :: struct {
	name: string,
	data: []byte,
}

// An imported character in canonical space (ImportedCharacter).
Rig_Character :: struct {
	name:              string,
	meshes:            []Rig_Mesh_Part,
	existing_bones:    []Rig_Source_Bone,
	has_existing_skin: bool,
	source_path:       string,
	import_warnings:   []string,
	materials:         []Rig_Source_Material,
	embedded_textures: []Rig_Embedded_Texture,
	// 0 X, 1 Y, 2 Z: the source file's up axis.
	source_up_axis:    int,
	source_unit_cm:    f32,
}

// A measured point (Landmark).
Rig_Landmark :: struct {
	role:       string,
	position:   [3]f32,
	confidence: f32,
	corrected:  bool,
}

// A hand's orientation: forward along the fingers, normal out of the palm's
// back (HandFrame).
Rig_Hand_Frame :: struct {
	forward:    [3]f32,
	normal:     [3]f32,
	confidence: f32,
}

// What the optional MediaPipe hand prior did for one hand (HandRefinementReport).
Rig_Hand_Refinement_Report :: struct {
	status:          string,
	views:           int,
	accepted_views:  int,
	adjusted_joints: int,
}

// The optional hand prior (IHandRefiner), plugged into hand detection; a nil
// refine means geometry only.
Rig_Hand_Refiner :: struct {
	refine: proc(data: rawptr, character: ^Rig_Character, anatomy: ^Rig_Anatomy, side: Rig_Side) -> Rig_Hand_Refinement_Report,
	data:   rawptr,
}

// Conservative voxelization with exterior flood fill and interior clearance
// (VolumeEvidence); see rig_volume.odin.
Rig_Volume_Evidence :: struct {
	cells:          []u8,
	clearance:      []i16,
	nx, ny, nz:     int,
	origin:         [3]f32,
	cell_size:      f32,
	interior_cells: int,
}

// Six orthographic depth envelopes (MultiViewEvidence); see rig_volume.odin.
Rig_View_Range :: struct {
	min, max: f32,
}

Rig_View :: struct {
	lateral: [3]f32,
	pixels:  map[[2]i32]Rig_View_Range,
}

Rig_Multi_View_Evidence :: struct {
	views: []Rig_View,
	cell:  f32,
}

// Every landmark and fitted frame of a character (Anatomy). points keeps the
// order landmarks were first set in, as the library's dictionary does.
Rig_Anatomy :: struct {
	points:                    [dynamic]Rig_Landmark,
	hands:                     [Rig_Side]Maybe(Rig_Hand_Frame),
	foot_ends:                 [Rig_Side]Maybe([3]f32),
	// Hand-region seeds, kept apart from the fitted wrist.
	palm_centers:              [Rig_Side]Maybe([3]f32),
	hand_ends:                 [Rig_Side]Maybe([3]f32),
	hand_refinements:          [Rig_Side]Maybe(Rig_Hand_Refinement_Report),
	// The geometric points a hand prior moved, for the final comparison.
	geometric_hand_points:     [dynamic]Rig_Landmark,
	pose:                      Rig_Character_Pose,
	unrecommended_import_pose: bool,
	symmetry_plane_x:          f32,
	centerline_corrected:      bool,
	height:                    f32,
	head_end:                  Maybe([3]f32),
	volume:                    ^Rig_Volume_Evidence,
	views:                     ^Rig_Multi_View_Evidence,
	warnings:                  [dynamic]string,
}

// A generated bone (RigBone): model-space bind position and rotation.
Rig_Bone :: struct {
	role:     string,
	name:     string,
	parent:   int,
	position: [3]f32,
	rotation: quaternion128,
	deform:   bool,
}

Rig_Influence :: struct {
	bone:   i32,
	weight: f32,
}

// Skin weights per mesh, per vertex: the influences, strongest first once
// cleaned up.
Rig_Weights :: [][][]Rig_Influence

Rig_Validation_Issue :: struct {
	code:    string,
	message: string,
	error:   bool,
	// The joint (bone role) the issue concerns, "" when it is about the rig
	// as a whole. Not in the library: the GUI focuses that joint.
	role:    string,
}

Rig_Stress_Result :: struct {
	pose:                    string,
	maximum_stretch:         f32,
	minimum_area_ratio:      f32,
	non_finite_vertices:     int,
	source_edge_length:      f32,
	deformed_edge_length:    f32,
	non_finite_measurements: int,
	reversed_triangles:      int,
	reversed_area_fraction:  f32,
	// The joint the pose bends (StressPose.Role). Not in the library's record.
	role:                    string,
}

Rig_Validation_Report :: struct {
	issues:              [dynamic]Rig_Validation_Issue,
	stress_tests:        [dynamic]Rig_Stress_Result,
	joint_stress_tests:  [dynamic]Rig_Stress_Result,
	native_stress_tests: [dynamic]Rig_Stress_Result,
	repairs:             int,
	repair_passes:       int,
}

// No errors and at least one stress test (ValidationReport.Passed).
rig_report_passed :: proc(r: Rig_Validation_Report) -> bool {
	for issue in r.issues {
		if issue.error {
			return false
		}
	}
	return len(r.stress_tests) > 0
}

// A generated rig (GeneratedRig).
Rig_Generated :: struct {
	profile: ^Rig_Profile,
	bones:   []Rig_Bone,
	weights: Rig_Weights,
	report:  Rig_Validation_Report,
	anatomy: ^Rig_Anatomy,
}

Rig_Axis :: enum u8 {
	X,
	Y,
	Z,
}

// A helper bone placed between two landmarks (BonePlacement).
Rig_Bone_Placement :: struct {
	start_role: string,
	end_role:   string,
	fraction:   f32,
}

// A profile bone (BoneDefinition). parent is "" for a root.
Rig_Bone_Definition :: struct {
	role:      string,
	name:      string,
	parent:    string,
	required:  bool,
	deform:    bool,
	roll:      f32,
	aim_axis:  Rig_Axis,
	placement: Maybe(Rig_Bone_Placement),
}

// How a stock skin shares weight across one limb joint (JointProfile): for
// each sample along the limb (RIG_JOINT_PROFILE_STEP apart, centred on the
// joint, in lower-limb lengths), the share of each bone.
Rig_Joint_Profile :: struct {
	name:   string,
	above:  string,
	joint:  string,
	below:  string,
	bones:  []string,
	shares: [][]f32,
}

RIG_JOINT_PROFILE_STEP :: f32(0.05)
RIG_JOINT_PROFILE_HALF :: 10

// The stock skinned mesh in reference space; weights index the reference
// armature (ReferenceSurface).
Rig_Reference_Surface :: struct {
	vertices:  [][3]f32,
	triangles: []i32,
	weights:   [][]Rig_Influence,
}

// A snapshot of an installed reference model in canonical centimetres
// (ReferenceArmature).
Rig_Reference_Armature :: struct {
	model_path:     string,
	// The reference's ModelDoc settings (constraints, IK, attachments), as
	// ReferenceModelDoc.Read gives them.
	model_doc:      string,
	model_scale:    f32,
	bones:          []Rig_Bone,
	joint_profiles: []Rig_Joint_Profile,
	surface:        ^Rig_Reference_Surface,
}

// The three complete reference rigs the rigger offers.
Rig_Profile_Kind :: enum u8 {
	Citizen,
	Human_Male,
	Human_Female,
}

// A rig profile (RigProfile). The three supported ones are references
// (rig_profile_load in rig_profiles.odin).
Rig_Profile :: struct {
	version:            int,
	id:                 string,
	name:               string,
	rest_pose:          Rig_Character_Pose,
	maximum_influences: int,
	bones:              []Rig_Bone_Definition,
	reference:          ^Rig_Reference_Armature,
}

// The library's wizard steps (WizardStep), values kept.
Rig_Wizard_Step :: enum u8 {
	Import     = 0,
	Body       = 1,
	Left_Hand  = 2,
	Right_Hand = 3,
	Generating = 4,
	Validation = 5,
	Finish     = 6,
	Centerline = 7,
}

// The rigging session (Wizard); procs in rig_wizard.odin.
Rig_Wizard :: struct {
	step:                    Rig_Wizard_Step,
	character:               ^Rig_Character,
	anatomy:                 ^Rig_Anatomy,
	rig:                     ^Rig_Generated,
	requested_pose:          Rig_Character_Pose,
	profile:                 ^Rig_Profile,
	hand_refiner:            Rig_Hand_Refiner,
	centerline_changed:      bool,
	revision:                i64,
	// -1 when not set (detected).
	finger_counts:           [Rig_Side]int,
	finger_counts_confirmed: bool,
	prepared_from_revision:  i64,
	prepared_from_step:      Rig_Wizard_Step,
}

// The fingers in profile order (Profiles.Fingers).
RIG_FINGERS := [5]string{"Thumb", "Index", "Middle", "Ring", "Pinky"}
