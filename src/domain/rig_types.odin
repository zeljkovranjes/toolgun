// The rigger's data: an imported character in the canonical space, the body
// and hand landmarks measured on it, rig profiles, the generated rig and its
// validation report. Ported from the humanoid-rigger library
// (Editor/Core/ImportedCharacter.cs, Wizard.cs, RigProfiles, Rigging,
// Validation/RigValidator.cs). Canonical space is X left, Y up, Z forward,
// in centimetres. Roles are the library's strings ("Hand.L", "Index2.R",
// "Reference:arm_upper_L_twist0").
package domain

import "../formats/model"

// The rest pose a character was modelled in (CharacterPose).
Rig_Character_Pose :: enum u8 {
	Auto,
	T_Pose,
	A_Pose_1,
	A_Pose_2,
	Relaxed,
	Unknown,
}

// The imported character and its parts are formats/model's (the readers make
// them); see there for each field.
Rig_Mesh_Kind :: model.Mesh_Kind
Rig_Mesh_Part :: model.Corner_Mesh
Rig_Source_Bone :: model.Source_Bone
Rig_Spec_Gloss_Material :: model.Spec_Gloss_Material
RIG_SPEC_GLOSS_DEFAULT :: model.SPEC_GLOSS_DEFAULT
Rig_Source_Material :: model.Source_Material
RIG_SOURCE_MATERIAL_DEFAULT :: model.SOURCE_MATERIAL_DEFAULT
Rig_Embedded_Texture :: model.Embedded_Texture
// An imported character in canonical space (ImportedCharacter).
Rig_Character :: model.Imported_Character

// The body side a landmark or hand belongs to: L is +X.
Rig_Side :: enum u8 {
	L,
	R,
}

RIG_SIDE_NAMES := [Rig_Side]string {
	.L = "L",
	.R = "R",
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
	source:                    ^Rig_Source_Pose,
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
	open_collar:               bool,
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
	// Not in the library's record either: the folded or crushed (area ratio
	// under .025) bind area over the surface measured, and the largest
	// single fold, face or patch, in rig_validation_fold_unit faces.
	folded_area_fraction:    f32,
	largest_fold:            f32,
}

Rig_Validation_Report :: struct {
	issues:              [dynamic]Rig_Validation_Issue,
	stress_tests:        [dynamic]Rig_Stress_Result,
	joint_stress_tests:  [dynamic]Rig_Stress_Result,
	native_stress_tests: [dynamic]Rig_Stress_Result,
	repairs:             int,
	repair_passes:       int,
	// The skin is the file's own (rig_extras.odin): nothing was solved,
	// so nothing was stress-tested.
	authored:            bool,
}

// No errors and at least one stress test (ValidationReport.Passed).
rig_report_passed :: proc(r: Rig_Validation_Report) -> bool {
	for issue in r.issues {
		if issue.error {
			return false
		}
	}
	return len(r.stress_tests) > 0 || r.authored
}

// Export can accept visible distortion, never a broken rig or invalid numbers.
// Keep this separate from rig_report_passed: solvers must still try to repair it.
rig_report_can_override :: proc(r: Rig_Validation_Report) -> bool {
	if len(r.stress_tests) == 0 {
		return false
	}
	has_deformation := false
	for issue in r.issues {
		if !issue.error {
			continue
		}
		switch issue.code {
		// Remote influences deform the wrong region, but unlike invalid
		// weights they still describe a valid, exportable skin.
		case "deformation", "joint-deformation", "native-deformation", "head-weight-bleeding", "weight-bleeding":
			has_deformation = true
		case:
			return false
		}
	}
	if !has_deformation {
		return false
	}
	for tests in ([3][]Rig_Stress_Result{r.stress_tests[:], r.joint_stress_tests[:], r.native_stress_tests[:]}) {
		for t in tests {
			if t.non_finite_vertices != 0 || t.non_finite_measurements != 0 || !rig_finite_f(t.maximum_stretch) || !rig_finite_f(t.minimum_area_ratio) {
				return false
			}
		}
	}
	return true
}

// A generated rig (GeneratedRig).
Rig_Generated :: struct {
	profile: ^Rig_Profile,
	bones:   []Rig_Bone,
	weights: Rig_Weights,
	report:  Rig_Validation_Report,
	anatomy: ^Rig_Anatomy,
	// The bones the file had beyond the profile's (rig_extras.odin), and
	// whether this rig left them out.
	extra_bones:    int,
	extras_dropped: bool,
	// The weights are the file's own, carried onto the profile's bones.
	authored:       bool,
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
	height_cm:      f32,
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
	// Where load, reset and continue report their stage and look for a
	// cancel (nil: nobody watches). Copies share it.
	progress:                ^Rig_Progress,
	// The library's own solvers, bit for bit (slower): for parity with it.
	// Off, the rig takes the port's faster solvers, whose results differ
	// from the library's in rounding.
	exact:                   bool,
	// Leaves out the file's own tail, hair and other extra bones; what
	// they moved then follows the profile bone they hung from.
	drop_extras:             bool,
	// Solves new weights for a file that has its own, which are kept
	// otherwise.
	new_skin:                bool,
}

// The fingers in profile order (Profiles.Fingers).
RIG_FINGERS := [5]string{"Thumb", "Index", "Middle", "Ring", "Pinky"}
