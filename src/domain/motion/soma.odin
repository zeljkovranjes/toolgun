package motion

import "core:fmt"
import "core:math/linalg"
import "core:strings"

import "../../domain"

// The SOMA skeleton, which MotionBricks' clips and motions are on: 77 joints
// in metres, Y up, facing +Z. Its rest pose is adapted from NVIDIA
// MotionBricks' SOMA rest skeleton, Copyright (c) 2026 NVIDIA CORPORATION &
// AFFILIATES, through sbox-motionbricks' SomaRestSkeleton.Generated.cs: see
// soma.LICENSE, which goes into every package.

@(private = "file")
Joint :: struct {
	name:     string,
	parent:   int,
	position: [3]f32,
	rotation: [4]f32,
}

@(private = "file", rodata)
JOINTS := [77]Joint {
	{"Hips", -1, {0, 1.01205397, 0}, {0.496573091, 0.503403544, 0.496573091, 0.503403604}},
	{"Spine1", 0, {0.0513111614, 0.000592522905, 0}, {0, 0, -0.00411132257, 0.999991536}},
	{"Spine2", 1, {0.0720605031, 0, 0}, {0, 0, -0.0295292977, 0.999563992}},
	{"Chest", 2, {0.0726196393, -0.000666302105, 0}, {0, 0, 0.0386971347, 0.999251008}},
	{"Neck1", 3, {0.263507634, 0, 0}, {0, 0, 0.150517613, 0.988607347}},
	{"Neck2", 4, {0.0787213519, 0, 0}, {0, 0, 0, 1.0}},
	{"Head", 5, {0.066592589, 0, 0}, {0, 0, -0.211552605, 0.977366626}},
	{"HeadEnd", 6, {0.161575109, 0.0015990478, 0}, {0, 0, 0, 1.0}},
	{"Jaw", 6, {0.00111156562, 0.0302134883, 0}, {0, 0, 0.00496979244, 0.999987662}},
	{"LeftEye", 6, {0.042951569, 0.0822395235, 0.0310583338}, {0.0330964513, 0.00100008259, 0.0972649157, 0.994707584}},
	{"RightEye", 6, {0.042951569, 0.082239531, -0.0310582463}, {-0.0330964737, -0.00100005371, 0.0972649232, 0.994707584}},
	{"LeftShoulder", 3, {0.23388426, 0.0503815413, 0.0161361229}, {0.125498831, -0.69588083, -0.123036504, 0.696320355}},
	{"LeftArm", 11, {0.157429993, 0, 0}, {0, 0, 0.1757413, 0.984436393}},
	{"LeftForeArm", 12, {0.289159983, 0, 0}, {0, 0, 0, 1.0}},
	{"LeftHand", 13, {0.270262003, 0, 0}, {0.0846660286, 0.000114181617, 0.000298082712, 0.996409357}},
	{"LeftHandThumb1", 14, {0.0208516382, 0.0331299417, 0.0083970977}, {0.470529199, -0.0429394767, 0.267821044, 0.839661002}},
	{"LeftHandThumb2", 15, {0.047045067, 0, 0}, {0.181556374, -0.140145659, -0.232387051, 0.945194542}},
	{"LeftHandThumb3", 16, {0.0285637733, 0, 0}, {0, 0, 0, 1.0}},
	{"LeftHandThumbEnd", 17, {0.0318059735, 0, 0}, {0, 0, 0, 1.0}},
	{"LeftHandIndex1", 14, {0.0317104273, 0.0227890294, 0.00121249282}, {-0.01230211, 0.00310586463, 0.0136542618, 0.999826312}},
	{"LeftHandIndex2", 19, {0.0632089302, 0, 0}, {-0.072394006, -0.00204915507, -0.014167631, 0.997273386}},
	{"LeftHandIndex3", 20, {0.0363553315, 0, 0}, {0, 0, 0, 1.0}},
	{"LeftHandIndex4", 21, {0.0232082121, 0, 0}, {0, 0, 0, 1.0}},
	{"LeftHandIndexEnd", 22, {0.0276122037, 0, 0}, {0, 0, 0, 1.0}},
	{"LeftHandMiddle1", 14, {0.0310092103, 0.00907314289, -0.00407913979}, {-0.0298773069, -0.0316924006, -0.0765272006, 0.996115804}},
	{"LeftHandMiddle2", 24, {0.0605453625, 0, 0}, {-0.0545678437, 0.0249945167, 0.0786353424, 0.995095015}},
	{"LeftHandMiddle3", 25, {0.0457407832, 0, 0}, {0, 0, 0, 1.0}},
	{"LeftHandMiddle4", 26, {0.0292486511, 0, 0}, {0, 0, 0, 1.0}},
	{"LeftHandMiddleEnd", 27, {0.0234143771, 0, 0}, {0, 0, 0, 1.0}},
	{"LeftHandRing1", 14, {0.0290411022, -0.00361243868, 0.000798688561}, {-0.0394768938, -0.0551166795, -0.108545259, 0.991777122}},
	{"LeftHandRing2", 29, {0.0588449128, 0, 0}, {-0.044638712, 0.0456271991, 0.112521857, 0.991596878}},
	{"LeftHandRing3", 30, {0.0436854735, 0, 0}, {0, 0, 0, 1.0}},
	{"LeftHandRing4", 31, {0.0267514884, 0, 0}, {0, 0, 0, 1.0}},
	{"LeftHandRingEnd", 32, {0.019415617, 0, 0}, {0, 0, 0, 1.0}},
	{"LeftHandPinky1", 14, {0.0286171064, -0.0163004082, 0.0056475047}, {-0.0708903074, -0.13774991, -0.150429577, 0.976406932}},
	{"LeftHandPinky2", 34, {0.0548765361, 0, 0}, {-0.0120566199, 0.124428667, 0.161253005, 0.978963554}},
	{"LeftHandPinky3", 35, {0.0309987795, 0, 0}, {0, 0, 0, 1.0}},
	{"LeftHandPinky4", 36, {0.0158496965, 0, 0}, {0, 0, 0, 1.0}},
	{"LeftHandPinkyEnd", 37, {0.0188384783, 0, 0}, {0, 0, 0, 1.0}},
	{"RightShoulder", 3, {0.233884811, 0.0503815413, -0.0161667932}, {0.69588083, 0.125498831, 0.696320355, 0.123036504}},
	{"RightArm", 39, {-0.157430679, 0, 0}, {0, 0, 0.1757413, 0.984436393}},
	{"RightForeArm", 40, {-0.289151102, 0, 0}, {0, 0, 0, 1.0}},
	{"RightHand", 41, {-0.270261884, 0, 0}, {0.0846660286, 0.000114181617, 0.000298082712, 0.996409357}},
	{"RightHandThumb1", 42, {-0.020850746, -0.0331300385, -0.00839646999}, {0.470542014, -0.0429459624, 0.267808646, 0.839657307}},
	{"RightHandThumb2", 43, {-0.0470470525, 0, 0}, {0.181544244, -0.140132755, -0.232381791, 0.945200086}},
	{"RightHandThumb3", 44, {-0.0285640117, 0, 0}, {0, 0, 0, 1.0}},
	{"RightHandThumbEnd", 45, {-0.0318059959, 0, 0}, {0, 0, 0, 1.0}},
	{"RightHandIndex1", 42, {-0.0317143798, -0.0227864664, -0.00121719891}, {-0.0122800758, 0.00314522791, 0.0136722205, 0.999826193}},
	{"RightHandIndex2", 47, {-0.0632067546, 0, 0}, {-0.0724159479, -0.00208686362, -0.0141888559, 0.997271419}},
	{"RightHandIndex3", 48, {-0.0363546684, 0, 0}, {0, 0, 0, 1.0}},
	{"RightHandIndex4", 49, {-0.0232084356, 0, 0}, {0, 0, 0, 1.0}},
	{"RightHandIndexEnd", 50, {-0.027612159, 0, 0}, {0, 0, 0, 1.0}},
	{"RightHandMiddle1", 42, {-0.0310103409, -0.00907285418, 0.0040788292}, {-0.0298782233, -0.0316895358, -0.076524131, 0.996116102}},
	{"RightHandMiddle2", 52, {-0.0605458468, 0, 0}, {-0.0545669608, 0.0249919221, 0.0786320344, 0.995095372}},
	{"RightHandMiddle3", 53, {-0.045740623, 0, 0}, {0, 0, 0, 1.0}},
	{"RightHandMiddle4", 54, {-0.0292481743, 0, 0}, {0, 0, 0, 1.0}},
	{"RightHandMiddleEnd", 55, {-0.0234147646, 0, 0}, {0, 0, 0, 1.0}},
	{"RightHandRing1", 42, {-0.029041402, 0.00361223146, -0.000798444555}, {-0.0394770466, -0.055112794, -0.108543471, 0.99177742}},
	{"RightHandRing2", 57, {-0.0588465855, 0, 0}, {-0.044638589, 0.0456234813, 0.112519756, 0.991597295}},
	{"RightHandRing3", 58, {-0.0436851457, 0, 0}, {0, 0, 0, 1.0}},
	{"RightHandRing4", 59, {-0.026752077, 0, 0}, {0, 0, 0, 1.0}},
	{"RightHandRingEnd", 60, {-0.0194155481, 0, 0}, {0, 0, 0, 1.0}},
	{"RightHandPinky1", 42, {-0.0286190696, 0.0163010489, -0.00564787071}, {-0.0708911717, -0.137748241, -0.15042378, 0.976408005}},
	{"RightHandPinky2", 62, {-0.0548768267, 0, 0}, {-0.0120558459, 0.12442749, 0.161247104, 0.978964686}},
	{"RightHandPinky3", 63, {-0.0309982263, 0, 0}, {0, 0, 0, 1.0}},
	{"RightHandPinky4", 64, {-0.0158499107, 0, 0}, {0, 0, 0, 1.0}},
	{"RightHandPinkyEnd", 65, {-0.0188388377, 0, 0}, {0, 0, 0, 1.0}},
	{"LeftLeg", 0, {-0.0830794498, 0.0212587155, 0.100068726}, {0, 0, 0.999976695, -0.00683047948}},
	{"LeftShin", 67, {0.433003008, 0, 0}, {0, 0, 0, 1.0}},
	{"LeftFoot", 68, {0.42424053, 0, 0}, {0, 0, -0.566942871, 0.823757112}},
	{"LeftToeBase", 69, {0.14132832, 0, 0}, {0.00023474975, 0.000699131982, -0.0412601158, 0.99914819}},
	{"LeftToeEnd", 70, {0.067743212, -0.0011824629, 0}, {0, 0, -0.00872653536, 0.999961913}},
	{"RightLeg", 0, {-0.0830791518, 0.0212587751, -0.100015}, {0, 0, 0.00683047948, 0.999976695}},
	{"RightShin", 72, {-0.433003634, 0, 0}, {0, 0, 0, 1.0}},
	{"RightFoot", 73, {-0.424240261, 0, 0}, {0, 0, -0.566942871, 0.823757112}},
	{"RightToeBase", 74, {-0.141328231, 0, 0}, {0.000234851745, 0.000699430762, -0.0412584841, 0.99914825}},
	{"RightToeEnd", 75, {-0.0677432194, 0.00118246267, 0}, {0, 0, -0.00872653536, 0.999961913}},
}

soma_skeleton :: proc(allocator := context.allocator) -> domain.Skeleton {
	bones := make([]domain.Bone, len(JOINTS), allocator)
	for joint, i in JOINTS {
		r := joint.rotation
		bones[i] = {
			name = joint.name,
			parent = joint.parent,
			rest = {translation = joint.position, rotation = quaternion(x = r.x, y = r.y, z = r.z, w = r.w), scale = 1},
		}
	}
	return {bones = bones, up_axis = .Y, unit_meters = 1, unit_stated = true}
}

@(private = "file")
Played :: struct {
	role:  domain.Role,
	joint: string,
}

// The joint that plays each role. A finger's first SOMA joint is its bone in
// the palm, so its three phalanges are the joints after it.
@(private = "file", rodata)
ROLES := [?]Played {
	{.Hips, "Hips"}, {.Spine_1, "Spine1"}, {.Spine_2, "Spine2"}, {.Spine_3, "Chest"}, {.Neck, "Neck1"}, {.Head, "Head"},
	{.Clavicle_L, "LeftShoulder"}, {.Upper_Arm_L, "LeftArm"}, {.Forearm_L, "LeftForeArm"}, {.Hand_L, "LeftHand"},
	{.Clavicle_R, "RightShoulder"}, {.Upper_Arm_R, "RightArm"}, {.Forearm_R, "RightForeArm"}, {.Hand_R, "RightHand"},
	{.Thigh_L, "LeftLeg"}, {.Calf_L, "LeftShin"}, {.Foot_L, "LeftFoot"}, {.Toe_L, "LeftToeBase"},
	{.Thigh_R, "RightLeg"}, {.Calf_R, "RightShin"}, {.Foot_R, "RightFoot"}, {.Toe_R, "RightToeBase"},
	{.Thumb_1_L, "LeftHandThumb1"}, {.Thumb_2_L, "LeftHandThumb2"}, {.Thumb_3_L, "LeftHandThumb3"},
	{.Index_1_L, "LeftHandIndex2"}, {.Index_2_L, "LeftHandIndex3"}, {.Index_3_L, "LeftHandIndex4"},
	{.Middle_1_L, "LeftHandMiddle2"}, {.Middle_2_L, "LeftHandMiddle3"}, {.Middle_3_L, "LeftHandMiddle4"},
	{.Ring_1_L, "LeftHandRing2"}, {.Ring_2_L, "LeftHandRing3"}, {.Ring_3_L, "LeftHandRing4"},
	{.Pinky_1_L, "LeftHandPinky2"}, {.Pinky_2_L, "LeftHandPinky3"}, {.Pinky_3_L, "LeftHandPinky4"},
	{.Thumb_1_R, "RightHandThumb1"}, {.Thumb_2_R, "RightHandThumb2"}, {.Thumb_3_R, "RightHandThumb3"},
	{.Index_1_R, "RightHandIndex2"}, {.Index_2_R, "RightHandIndex3"}, {.Index_3_R, "RightHandIndex4"},
	{.Middle_1_R, "RightHandMiddle2"}, {.Middle_2_R, "RightHandMiddle3"}, {.Middle_3_R, "RightHandMiddle4"},
	{.Ring_1_R, "RightHandRing2"}, {.Ring_2_R, "RightHandRing3"}, {.Ring_3_R, "RightHandRing4"},
	{.Pinky_1_R, "RightHandPinky2"}, {.Pinky_2_R, "RightHandPinky3"}, {.Pinky_3_R, "RightHandPinky4"},
}

soma_mapping :: proc() -> domain.Bone_Mapping {
	mapping := domain.mapping_empty()
	for played in ROLES {
		for joint, i in JOINTS {
			if joint.name == played.joint {
				mapping.bones[played.role], mapping.confidence[played.role] = i, 1
			}
		}
	}
	return mapping
}

// The rate MotionBricks counts a pose's frames in.
CLIP_RATE :: 30

// A clip on the SOMA skeleton as MotionBricks' .clip.json: in runtime space
// (Z up, metres, facing -Y at the start), which only the hips feel; every other
// joint turns within its parent. The clip starts over the ground's origin.
// Joints that keep their rest all through are left out.
clip_write :: proc(clip: domain.Clip, source: string, allocator := context.allocator) -> string {
	// A quarter turn about X takes Y up to Z up.
	UP :: quaternion128(0.7071067811865476) + quaternion(x = f32(0.7071067811865476), y = 0, z = 0, w = 0)
	MOVED :: 1e-4
	rest := soma_skeleton(context.temp_allocator)
	frames, count := clip.frames, clip.bone_count
	moves := make([]bool, count, context.temp_allocator)
	moves[0] = true
	for i in 1 ..< count {
		for f in 0 ..< frames {
			q, r := clip.rotations[f * count + i], rest.bones[i].rest.rotation
			if 1 - abs(q.x * r.x + q.y * r.y + q.z * r.z + q.w * r.w) > MOVED * MOVED {
				moves[i] = true
				break
			}
		}
	}
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"format":"motionbricks.clip","schema_version":1,"skeleton":"soma",`)
	name, _ := strings.replace_all(source, "\\", "/", context.temp_allocator)
	name, _ = strings.replace_all(name, "\"", "'", context.temp_allocator)
	fmt.sbprintf(&b, "\n\"source\":\"%s\",\n\"sample_rate\":%d,\"frame_count\":%d,\n\"joints\":[", name, CLIP_RATE, frames)
	first := true
	for joint, i in JOINTS {
		if moves[i] {
			fmt.sbprintf(&b, "%s\"%s\"", first ? "" : ",", joint.name)
			first = false
		}
	}
	strings.write_string(&b, "],\n\"root_positions\":[")
	start := clip.translations[0]
	for f in 0 ..< frames {
		p := clip.translations[f * count]
		fmt.sbprintf(&b, "%s%.4f,%.4f,%.4f", f == 0 ? "" : ",", p.x - start.x, -(p.z - start.z), p.y)
	}
	strings.write_string(&b, "],\n\"rotations\":[")
	first = true
	for f in 0 ..< frames {
		for i in 0 ..< count {
			if !moves[i] {
				continue
			}
			q := clip.rotations[f * count + i]
			if i == 0 {
				q = UP * q
			}
			q = linalg.quaternion_normalize(q)
			fmt.sbprintf(&b, "%s%.5f,%.5f,%.5f,%.5f", first ? "" : ",", q.x, q.y, q.z, q.w)
			first = false
		}
	}
	strings.write_string(&b, "]}\n")
	return strings.to_string(b)
}
