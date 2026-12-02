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

The s&box Citizen and Human come from the local install (`toolgun engine`):
`addons/citizen/Assets/models/citizen/citizen.vmdl` and `.../citizen_human/human.vmdl`.
