# Retargeter fixtures

Large files stay out of git under `/tmp/toolgun-fixtures/`; tests skip what is missing.

| Path under /tmp/toolgun-fixtures | Rig | Where from |
|---|---|---|
| khronos/Fox.glb, CesiumMan.glb, RiggedFigure.glb | quadruped, humanoids | https://github.com/KhronosGroup/glTF-Sample-Assets (Models/*/glTF-Binary) |
| quaternius/{Cat,Dog,Wolf,Eagle,Rat,Snake,Spider}.glb | animals (CC0) | https://raw.githubusercontent.com/QuirkyCort/gears/master/public/models/Quaternius%20-%20Animals/ |
| quaternius/{Horse,Pug}.glb | farm animals (CC0) | same repo, `Quaternius - Farm Animals/` |
| kimodo/ue5-manny.glb, soma-robot.glb | UE5 Mannequin (CC-BY-4.0) | https://huggingface.co/datasets/MazenVR/kimodo-rigs |
| valve/kleiner.mdl, combine_soldier.mdl | Valve Biped | Garry's Mod `garrysmod_dir.vpk`, models/player/ (extracted with a VPK reader) |
| vm/state/library/*/mixamo_Reload.fbx, char_m_01.fbx, soma_character.fbx, kneesoup_char_m_01.glb, picasso_citizen.fbx, rigged.glb, giraffe.glb | Mixamo, s&box-named, SOMA, auto-rigged meshes | fixtures host VM 104 (ai-compute, 192.168.1.215), `/home/zeljko/animation/state/library/` |
| vm/datasets/lafan1/bvh/aiming1_subject1.bvh, cmu/repo/data/016/16_01.bvh, 100style/bvh/Cat/Cat_BR.bvh | BVH mocap | same VM, `/home/zeljko/animation/datasets/` |
| humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/**, dev/corpus/**, dev/m10/out/*.bvh, tests/** | humanoid-retargeter's original fixtures: Mixamo, Citizen, s&box Human, UE4 Mannequin, ActorCore CC, Auto-Rig Pro, Advanced Skeleton, CMU/DAZ/MakeHuman BVH, RenderWare `.anm`/`.an5`/`.dff`, EA ANT `.cba`, KV3 `.vmdl` | VM 102 (docker-services, 192.168.20.108) RustFS object store, `/srv/docker-data/rustfs/chomnr-private/02-projects/Zeljko Vranjes/humanoid-retargeter/` (objects decoded from `xl.meta`/`part.1`); their own origins are in `dev/corpus/SOURCES.md` |
| vm/datasets/lafan1/*.bvh (8 clips), cmu/*.bvh (6 clips), 100style/*_FW.bvh (4 clips) | LaFAN1, CMU, 100STYLE BVH | VM 104, `/home/zeljko/animation/datasets/` |
| vm/state/library/{338cfce63255c7db,58212d28ad0e57d5,669c01ce44d9e5f4,9ee4f6fec2a9cb18,af3f7c4af8b70ba5,dcc742f50afd7893,f2b8a95b1779b1b3}/* | Mixamo GLB export, s&box Human (char_f_01, char_m_02, bat swing, idle), Citizen Human REF, Kimodo SOMA motion | VM 104 animation library (same path as above) |
| kimodo/ue5-quinn.glb | UE5 Quinn | https://huggingface.co/datasets/MazenVR/kimodo-rigs |
| kimodo/ue5-anims/manny_cmu_{02_08_walk,62_07}.{fbx,glb} | UE5 Manny with animation | animation workspace retarget of library clips cmu/002/02_08 and cmu/062/62_07 onto ue5-manny.glb |
| threejs/gltf/{Soldier,Xbot,Michelle,RobotExpressive/RobotExpressive,Horse,Flamingo,Parrot,Stork,readyplayer.me,kira,facecap}.glb, fbx/{Samba Dancing,mixamo,ball_anims_asc_2018}.fbx, fbx/archer/*, fbx/warrior/*, bvh/pirouette.bvh | Mixamo, ReadyPlayerMe, morph-target animals, Biped, ASCII FBX | https://github.com/mrdoob/three.js/tree/dev/examples/models |
| assimp/{pyramob_ascii,pyramob_binary,multiple_animations_test,anims_with_full_rotations_between_keys}.fbx | ASCII and binary FBX 2013 | https://github.com/assimp/assimp/tree/master/test/models-nonbsd/FBX/2013_ASCII and 2013_BINARY |
| assimp/{animation_with_skeleton,huesitos,spider}.fbx, Boxing_Toes.bvh | small rigs, BVH | https://github.com/assimp/assimp/tree/master/test/models (FBX/, BVH/) |
| khronos/{BrainStem,RiggedSimple,RecursiveSkeletons,VirtualCity}.glb, SimpleSkin/SimpleSkin.gltf | glTF skins | https://github.com/KhronosGroup/glTF-Sample-Assets (glTF-Binary, glTF-Embedded) |
| quaternius/ultimatedanimatedcharacter/*.glb, ultimateanimatedanimals/*.glb, animatedmech/george.glb, ual/UAL1_Standard.fbx, ual/AnimationLibrary_Godot_Standard.{gltf,bin}, trex_unrigged.glb | Ultimate Animated Character Pack, Ultimate Animated Animals, mech, Universal Animation Library (CC0); trex is an unrigged negative case | https://github.com/Papyszoo/CC0-Public-Domain-Models/tree/main/packs, https://github.com/IAFahim/quaternius.universalAnimationLibrary.standard, https://github.com/J-Ponzo/gltf-universal-animation-library |
| quaternius/cute-monsters/{Bat,Crab,Cthulhu,Cyclops}.glb, kenney/astroFemaleA.glb, gears-iceage/{Mammoth,SabreTooth,Sloth}.glb | monsters, Kenney character, ice-age animals | https://github.com/QuirkyCort/gears/tree/master/public/models |
| kaykit/{knight,skeleton_minion}.glb, kenney/character_medium.glb | KayKit adventurers and skeletons, Kenney animated characters (CC0) | https://github.com/Papyszoo/CC0-Public-Domain-Models/tree/main/packs |
| truebones-zoo/*.bvh (14 clips) | Truebones Zoo animal BVH (dog, cat, horse, elephant, bird, bat, wyvern, pteranodon, flamingo, chicken, crab, centipede, anaconda, shark) | https://huggingface.co/datasets/kehong/MoCapAnythingV2-data-sample (zoo1030/bvh/*/y0.bvh) |
| mmd/animasa/miku.pmx (+ .spa), mmd/YumemiNemu/YumemiNemu_mmd.pmx (+ t/), mmd/vmd/{walk,2,world-is-mine}.vmd | MMD PMX models and VMD motions | https://github.com/tomlim2/mmd-anju (samples/), https://github.com/To-Fujita/3D_DeskTop_Mascot_with_MMD_Models (bin/Debug/Data/), https://github.com/bear0830/mmd |
| unitychan/{CandyRockStar,C86unitychan_001_SAK01_Final,Hand_expression}.fbx, Textures/*.tga | Unity-Chan (face bones, Unity humanoid) | https://github.com/unity3d-jp/unitychan-crs (Assets/UnityChan/) |
| vrm/VRM1_Constraint_Twist_Sample.{vrm,glb} | VRM 1.0 with twist constraints | https://github.com/pixiv/three-vrm (packages/three-vrm/examples/models/) |

The s&box Citizen and Human come from the local install (`toolgun engine`):
`addons/citizen/Assets/models/citizen/citizen.vmdl` and `.../citizen_human/human.vmdl`.
