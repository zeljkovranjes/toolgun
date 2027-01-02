// The toolgun command line: wires the use cases to the operating system and
// prints what they return.
package main

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../adapters"
import "../domain"
import "../presenters"
import "../usecases"

EXIT_OK :: 0
EXIT_FAILURE :: 1
EXIT_USAGE :: 2
// A check that could not look: 1 is that it found something.
EXIT_NOT_RUN :: 3

USAGE :: `toolgun, a toolkit for s&box developers

Usage:
  toolgun doctor [--engine DIR] [--offline] [--json] [--fix [--no-hook] [--dry-run] [--yes]]
  toolgun engine [--engine DIR] [--choose] [--use DIR]
  toolgun setup [--source] [--folder DIR] [--no-hook] [--dry-run] [--yes]
  toolgun project info [PATH]
  toolgun project check [PATH]
  toolgun project list [DIR]
  toolgun project open [PATH] [--engine DIR] [--dry-run]
  toolgun project templates [--engine DIR]
  toolgun project new TITLE [--template NAME] [--folder DIR] [--engine DIR]
  toolgun project move PATH [--to DIR] [--dry-run] [--remove-old] [--yes]
  toolgun update [--engine DIR] [--branch NAME] [--editor] [--restart-steam] [--all] [--dry-run]
  toolgun branch [NAME] [--engine DIR] [--restart-steam] [--dry-run] [--json]
  toolgun rig ADDON.gma --extract --to DIR [--fbx] [--glb] [--vmdl] [--engine DIR]
  toolgun rig ADDON.gma --model models/path.mdl --profile citizen|human-male|human-female --to FILE.vmdl
  toolgun rig ADDON.gma|MODEL.mdl --gmod-compat --to NEW.gma   Write a local geometry override for the s&box GMod mount
  toolgun rig FILE --profile citizen|human-male|human-female|CREATURE [--fingers L,R]
                          [--facing auto|+x|-x|+z|-z] [--add-bone PARENT[/CHILD]=NAME ...] [--remove-bone LEAF ...]
                          [--template FILE.json] [--save-template FILE.json] [--picture FILE.png]
                          [--up auto|keep|-y|+z|-z|+x|-x] [--unit keep|m|dm|cm|mm|in] [--centerline X] [--point ROLE=X,Y,Z ...] [--pose auto|t|a1|a2|relaxed]
                          [--hand-prior] [--to FILE.vmdl|.fbx|.gltf|.glb|.obj ...] [--engine DIR]
                          [--json] [--timing] [--exact] [--ragdoll|--no-ragdoll] [--sway] [--allow-deformation-errors] [--meshopt] [--match-height] [--z-up]
                          [--strip-rig] [--new-skin] [--drop-extra-bones] [--joint-volume]
                          [--attach MESH[:MATERIAL][@X,Y,Z]=ROLE ...] (one-based indices, offsets in cm)
  toolgun actionmesh install [--models DIR] [--python FILE]   Download / verify local models (19.86 GB)
  toolgun actionmesh VIDEO|FRAMES|ANIMATED.glb --to DIR [--asset MESH.glb|MESH.obj]
                          [--repo ACTIONMESHV2_DIR | --hosted] [--python FILE] [--models DIR]
                          [--start N] [--stride N] [--limit N] [--seed N] [--fps N]
                          [--low-vram] [--save-frames] [--morph] [--glb-only]
                          [--standard-rig] [--anatomy NAME] [--motion] [--mesh] [--static-mesh]
                          [--blend] [--render]
                          [--blender FILE] [--azimuth N] [--elevation N] [--size N] [--samples N]
    Skinned by default: native animation.fbx + mesh.fbx. Only --blend and --render need Blender.
    --standard-rig fits named bones to skinned or morph motion and writes mesh + motion in standard.fbx.
    Add --motion or --mesh for separate fitted FBXs. Cannot combine with --glb-only.
    --anatomy implies --standard-rig: auto (default), humanoid, quadruped, winged-humanoid, bird,
    dragon, spider, insect, snake or generic.
    --hosted uploads video and optional mesh to facebook/ActionMeshV2 (pip install gradio_client).
    Model and generated outputs: noncommercial research only.
  toolgun mocap install [--models DIR]   Verify or download body and finger models (8.25 GB)
  toolgun mocap weights [--models DIR]
  toolgun mocap status       Show the detected capture backend without downloading
  toolgun mocap cuda         Install the optional NVIDIA runtime for this user (Windows or Linux)
  toolgun mocap ffmpeg       Prepare the local video decoder before opening a video
  toolgun mocap VIDEO|FILE.hmotion --to NEW.fbx [--models DIR] [--smooth 0..1]
      [--start SECONDS] [--end SECONDS] [--camera auto|still|moving|raw]
  toolgun retarget map FILE [--preset NAME] [--target FILE] [--engine DIR] [--json] [--unit keep|m|dm|cm|mm|in]
  toolgun retarget clips FILE [--engine DIR] [--unit keep|m|dm|cm|mm|in]
  toolgun retarget check FILE... [--engine DIR] [--summary] [--unit keep|m|dm|cm|mm|in]
  toolgun retarget presets
  toolgun retarget save-preset FILE NAME [--preset NAME]
  toolgun retarget mapping-export SOURCE TARGET --to FILE.json [--preset NAME]
                          [--target-preset NAME] [--engine DIR] [--unit keep|m|dm|cm|mm|in]
  toolgun retarget mapping-import FILE.json SOURCE TARGET --save NAME [--engine DIR] [--unit keep|m|dm|cm|mm|in]
  toolgun retarget export FILE --to NEW.vmdl [--clips A,B] [--trim [CLIP:]A-B,...]
                          [--cut [CLIP:]A-B,...] [--additive first|rest|CLIP:FRAME]
                          [--preset citizen|npc-basic|pet-locomotion|FILE.json] [--slot NAME=CLIP]
                          [--attach NAME:BONE] [--bodygroup GROUP=MESH,MESH,...]
                          [--material SLOT=PATH.vmat] [--material-group NAME=FROM:TO,...]
                          [--sway] [--fit-collision]
                          [--mirror] [--engine DIR] [--dry-run] [--unit keep|m|dm|cm|mm|in]
  toolgun retarget append VMDL --clip FILE[:CLIP] [--as NAME] [--replace NAME]
                          [--trim A-B | --cut A-B] [--loop auto|on|off] [--no-footsteps]
                          [--no-motion-extraction] [--additive first|rest|CLIP:FRAME]
                          [--mirror] [--engine DIR] [--dry-run] [--unit keep|m|dm|cm|mm|in]
  toolgun retarget mirror VMDL_OR_FILE --clip NAME [--as NAME]
                          (--to NEW.vmdl | --append VMDL) [--engine DIR] [--dry-run] [--unit keep|m|dm|cm|mm|in]
  toolgun retarget convert FILE[:CLIP,...] (--target VMDL --to NEW.vmdl | --append VMDL)
                          [--preset NAME] [--target-preset NAME] [--passes LIST] [--penetration legacy|guard]
                          [--reference auto|t|a|rest] [--proportion-trick on|off|source]
                          [--proportion-trick-source] [--additive first|rest|CLIP:FRAME] [--mirror]
                          [--natural LIST|none] [--twist MODE]
                          [--root-scale X] [--in-place] [--no-names] [--engine DIR] [--dry-run]
                          [--no-footsteps] [--no-motion-extraction]
                          [--trim [CLIP:]A-B,...] [--cut [CLIP:]A-B,...] [--split FIRST-LAST:NAME,...]
                          [--speed X] [--fps N] [--reverse] [--root-motion auto|keep|in-place|extract]
                          [--loop auto|on|off] [--loop-blend S] [--ground on|off]
                          [--reduce on|DEGREES,SHARE] [--names source|motion] [--graph]
                          [--report text|json]
                          [--mode auto|patch] [--examples FILE[:CLIP],...] [--pair SRC=TGT,...]
                          [--unpair TGT,...]
                          [--patch-frames N] [--patch-stride N] [--patch-iterations N]
                          [--patch-weights MAPPED,UNMAPPED] [--patch-noise X] [--patch-seed N]
                          [--patch-velocity X] [--patch-turn X] [--patch-reference mean|rest]
                          [--patch-loop X] [--patch-threads N]
                          [--reach] [--reach-strength X] [--travel proportional|source]
                          [--travel-multiplier X] [--hip-offset M] [--foot-reach P[,R]]
                          [--foot-reach-left P[,R]] [--foot-reach-right P[,R]] [--hand-reach P[,R]]
                          [--hand-reach-left P[,R]] [--hand-reach-right P[,R]]
                          [--hand-mode chest|calibrated] [--ankle-solver staged|guided]
                          [--knee-extension X] [--knee-bend X] [--no-floor-contact]
                          [--foot-stiffness X] [--source-floor soles|origin] [--target-floor soles|origin]
                          [--source-floor-offset M] [--target-floor-offset M]
                          [--heel-marker OUT,UP,FWD] [--ball-marker OUT,UP,FWD] [--unit keep|m|dm|cm|mm|in]
  toolgun retarget smart-port --source MODEL --target CHARACTER --to DIR --name NAME
                          [--mode setup|add] [--graph PATH] [--keep LIST] [--role ROLE=BONE,...]
                          [--only LIST|@FILE] [--exclude LIST|@FILE] [--dedupe]
                          [--proportion-trick on|off] [--root DIR,...] [--engine DIR] [--timing]
  toolgun retarget stock [--search TEXT] [--graph TEXT] [--folder TEXT] [--loop on|off]
                          [--additive on|off] [--only LIST|@FILE] [--exclude LIST|@FILE]
                          [--duplicates] [--dedupe] [--root DIR,...] [--engine DIR]
  toolgun retarget duo --a SRC[:TRACK] --a-target VMDL --b SRC[:TRACK] --b-target VMDL
                          (--to DIR | --append) [--a-clip NAME] [--b-clip NAME] [--name NAME]
                          [--a-preset NAME] [--a-target-preset NAME] (and --b-...) [--passes LIST]
                          [--world-scale X] [--own-offsets on|off] [--engine DIR] [--dry-run]
                          [--contact-near X] [--contact-speed X] [--contact-touch X]
                          [--contact-fill S] [--contact-min S]
                          [--point-blend S] [--trunk-reach X] [--max-reach X] [--reach-tolerance X]
                          [--max-lean DEG] [--max-crouch X] [--max-shift X] [--ik-iterations N]
                          [--hold on|off] [--separate-rounds N] [--separate-tolerance X]
                          [--mode auto|point|mesh] [--point-max-contacts N]
                          [--point-max-seconds S] [--point-max-share X]
                          [--mesh-laplacian X] [--mesh-bones X]
                          [--mesh-acceleration X] [--mesh-goals X] [--mesh-collision X]
                          [--mesh-balance X] [--key-spacing N] [--mesh-iterations N]
                          [--mesh-sweeps N] [--window-iterations N] [--mesh-threads N] [--unit keep|m|dm|cm|mm|in]
  toolgun retarget fit MODEL [CLIPS...] --contact WHAT=KIND@HEIGHT[,...] [--clips A,B]
                          [--to FILE | --replace] [--dry-run] [--force] [--overwrite]
                          [--contract FILE.anim.json] [--json] [--engine DIR] [--unit keep|m|dm|cm|mm|in]
  toolgun arm inspect FILE [--target] [--graph PATH] [--fps N] [--project DIR]
                          [--engine DIR] [--json]
  toolgun arm map FILE [--target] [--mapping FILE.json] [--palm SIDE=FX,FY,FZ:DX,DY,DZ]
                          [--save] [--graph PATH] [--project DIR] [--engine DIR] [--json]
  toolgun arm convert SOURCE[:CLIP,...]... --target FILE|human|citizen --project DIR
                          [--to MODEL.vmdl] [--fps N] [--graph PATH] [--graph-system auto|ag1|ag2]
                          [--no-graph] [--no-backup] [--weapon-compatible] [--no-source-tracks]
                          [--no-ik] [--no-travel] [--no-travel-scale] [--no-grip] [--offset X,Y,Z]
                          [--dry-run] [--json] [--engine DIR]
  toolgun arm api describe | submit REQUEST.json [--project DIR] [--engine DIR]
  toolgun arm mano REQUEST.json [--engine DIR]
  toolgun weapon FILE [--project DIR] [--character citizen|human] [--type TYPE] [--hold N]
                          [--name NAME] [--setup FILE.weapon.json] [--folder DIR]
                          [--eye X,Y,Z] [--eye-angles P,Y,R] [--fov DEG] [--eye-auto]
                          [--offset X,Y,Z] [--offset-angles P,Y,R] [--hand-r X,Y,Z] [--hand-l X,Y,Z] [--grip-auto]
                          [--arms on|off] [--stats NAME=N,...] [--stats-auto] [--category NAME]
                          [--attach PART,...|none] [--attach-set PART:NAME=N,...;...]
                          [--sounds ACTION=FILE,...;...|auto|off] [--flash|--shells|--blast standard|off|PREFAB]
                          [--eject X,Y,Z|auto] [--throw explode|burn|stick|auto]
                          [--skins NAME=SOURCE,...;...|none]
                          [--thumbnail FILE|auto] [--thumbnail-menu NAME=N,...] [--thumbnail-icon NAME=N,...]
                          [--scale N | --length IN | --scale-auto] [--fit real|character]
                          [--stock-download] [--stock-style STYLE] [--third-person FILES|auto|off] [--engine DIR]
                          [--dry-run] [--json] [--timing]
  toolgun hold item FILE --to NEW.hold_item.json [--name NAME] [--use none|shoulder|eyes|mouth|ear|chest] [--type TYPE] [--action ACTION] [--round] [--overwrite]
  toolgun hold start FILE --to FOLDER [--clip NAME] [--from SECONDS] [--until SECONDS] [--engine DIR]
  toolgun hold fit FOLDER [--item FILE.hold_item.json] [--action drink|eat|call|look|smoke|read|aim|carry|carry-both] [--round]
  toolgun hold save FOLDER --to NEW.fbx|.glb|.gltf [--item FILE.hold_item.json] [--overwrite]
  toolgun hold keep FOLDER [--item 1|2]
  toolgun hold send FILE --to PROJECT [--character NAME] [--clip NAME] [--from SECONDS] [--until SECONDS] [--engine DIR]
  toolgun hold clean FOLDER [--feet 0..1] [--calm 0..1] [--engine DIR]
  toolgun guide [creature|person]
  toolgun character FILE --to NEW.vmdl [--profile human-male|human-female|citizen|CREATURE|existing]
                          [--clips FILE|FOLDER,...] [--videos FILE|FOLDER,...] [--face HEAD] [--sway]
                          [--no-ragdoll] [--in-place] [--film FOLDER] [--unit keep|m|dm|cm|mm|in] [--allow-deformation-errors]
                          [--engine DIR] [--dry-run]
  toolgun anim check MODEL [CLIPS...] [--clips A,B] [--contract FILE.anim.json] [--save-contract]
                          [--prove] [--fail-on fault|warning|never] [--json] [--engine DIR] [--unit keep|m|dm|cm|mm|in]
  toolgun anim duo MODEL_A [MODEL_B] [--clips A,B] [--offset X,Y,Z,DEG] [--check | --fix]
                          [--contact HAND=PART,...] [--to-a FILE] [--to-b FILE] [--replace] [--overwrite]
                          [--contract-a FILE] [--contract-b FILE] [--json] [--engine DIR] [--unit keep|m|dm|cm|mm|in]
  toolgun ragdoll MODEL [--to NEW.vmdl] [--mode auto|humanoid|chain] [--reference human|citizen]
                          [--density KG_M3] [--mass KG] [--percentile P] [--capsules]
                          [--surface NAME] [--no-hitboxes|--keep-hitboxes] [--lists shapes,joints,masses,hitboxes]
                          [--edit BONE:KEY=VALUE,...] [--hitbox NAME:KEY=VALUE,...]
                          [--add-hitbox BONE[:KEY=VALUE,...]] [--remove-hitbox NAME]
                          [--compare] [--no-backup] [--dry-run]
                          [--json] [--timing] [--engine DIR] [--unit keep|m|dm|cm|mm|in]
  toolgun body MODEL [--to NEW.vmdl] [--gibs on|off] [--sway on|off] [--mass KG]
                          [--unit keep|m|dm|cm|mm|in] [--picture FILE.png] [--limbs-only] [--no-backup] [--dry-run] [--json] [--engine DIR]
  toolgun walk MODEL [--speed M_S] [--as clip|live|both] [--to FILE] [--name walk]
                          [--gait auto|walk|trot|run|pace|gallop|wave|ripple|tripod]
                          [--step-height F] [--stride F] [--bob F] [--lean F] [--turn DEG_S]
                          [--root-motion in-place|extract|keep] [--dry-run] [--json] [--engine DIR]
                          [--unit keep|m|dm|cm|mm|in]
  toolgun sway MODEL [--to NEW.vmdl] [--set BONE:PRESET[,KEY=VALUE...]] [--clear]
                          [--soft X,Y,Z,NX,NY,NZ,RADIUS[,alone][,name=soft_1]] [--remove-soft BONE]
                          [--no-backup] [--dry-run] [--json] [--timing] [--engine DIR] [--unit keep|m|dm|cm|mm|in]
  toolgun lod MODEL [--to NEW.vmdl] [--levels 0.5,0.25,0.12] [--thresholds T,...]
                          [--max-error PERCENT] [--pixel-error PX] [--no-lods]
                          [--collision hulls|follow|hull|box|sphere|capsule|none] [--hulls N]
                          [--hull-vertices N] [--resolution VOXELS] [--surface NAME]
                          [--within CM] [--keep WORD,...]
                          [--replace-ragdoll] [--no-backup] [--dry-run] [--json]
                          [--timing] [--engine DIR] [--unit keep|m|dm|cm|mm|in]
  toolgun collide check MODEL.vmdl|FOLDER|PROJECT [--within CM] [--json] [--engine DIR]
  toolgun collide fit MODEL [--to NEW.vmdl] [--within CM] [--max-hulls N] [--keep WORD,...]
                          [--force] [--surface NAME] [--no-backup] [--dry-run] [--json] [--engine DIR]
                          [--unit keep|m|dm|cm|mm|in]
  toolgun motionbricks clip FILE --to NEW.clip.json [--clip NAME] [--overwrite] [--engine DIR] (disabled)
  toolgun convert FILE --to NEW.fbx|.glb|.gltf|.bvh [--model MODEL.pmx] [--clips NAME,...]
                          [--split-clips] [--animation-only] [--overwrite] [--dry-run] [--json]
                          [--unit keep|m|dm|cm|mm|in]
  toolgun gibs MODEL [--to NEW.vmdl] [--reset]
                          [--preset window|crate|vase|brick-wall|metal-barrel|explosive-barrel]
                          [--limbs 0..3] [--slices LIST] [--choices LIST] [--for auto|prop|character]
                          [--style auto|glass|wood|stone|metal|parts|cuts] [--parts auto|on|off]
                          [--pieces N] [--variation 0..1] [--smallest INCHES] [--seed N]
                          [--impact X,Y,Z|centre] [--grain auto|x|y|z|X,Y,Z] [--rough 0..1] [--detail 0..4]
                          [--openings auto|close|sheet] [--thickness INCHES] [--wall auto|solid|INCHES]
                          [--inside auto|flesh|machine|clean|outside|KIND|PATH.vmat|PATH.png] [--inside-size INCHES]
                          [--surface NAME] [--mass KG] [--hulls N] [--collision auto|keep|make]
                          [--break-sound auto|none|PATH.sound] [--health N] [--impact-speed N]
                          [--impact-damage N] [--flammable on|off] [--explosive on|off]
                          [--blast-damage N] [--blast-radius INCHES] [--blast-force N]
                          [--fade SECONDS] [--local-below INCHES]
                          [--second N] [--second-share PERCENT] [--second-health N]
                          [--prefab on|off] [--static on|off]
                          [--picture FILE.png] [--pieces-only [--keep-settings]]
                          [--no-backup] [--dry-run] [--json] [--timing] [--engine DIR] [--unit keep|m|dm|cm|mm|in]
  toolgun anim film MODEL [CLIPS...] [--clips A,B] --to DIR [--views front,side,top,quarter]
                          [--slow 4] [--max-mb 20] [--only mp4,sheet,gif] [--size WxH]
                          [--marks] [--contract FILE] [--json] [--engine DIR] [--unit keep|m|dm|cm|mm|in]
  toolgun anim events MODEL [CLIPS...] [--clips A,B]
                          [--sound step=PATH,land=PATH,hit=PATH] [--add CLIP:SECONDS=PATH[@BONE] ...]
                          [--write] [--contract FILE] [--json] [--engine DIR] [--unit keep|m|dm|cm|mm|in]
  toolgun face shapes FILE [--engine DIR]
  toolgun face transfer SOURCE TARGET --to NEW.vmdl [--markers FILE] [--save-markers FILE]
                          [--source-front AXIS] [--target-front AXIS] [--only NAME,...]
                          [--part NAME=KIND,...] [--dry-run] [--timing] [--engine DIR] [--unit keep|m|dm|cm|mm|in]
  toolgun material scan SOURCE... [--target T] [--json]
  toolgun material convert SOURCE... --to DIR [--target auto|complex|simple|glass|unlit|terrain|decal]
                          [--size original|4k|2k|1k|512] [--normal auto|opengl|directx|keep|flip]
                          [--format png|tga] [--models] [--set NAME:KEY=VALUE,...] [--no-alpha]
                          [--reencode] [--threads N] [--dry-run] [--timing]
  toolgun material normals IMAGE...
  toolgun shader quality FILE [--name NAME] [--mode combo|attribute]
                          [--follow postprocess|ao|texture|shadows|fog|water|project]
                          [--to NAME.shader] [--set ID=LOWEST,LOW,MEDIUM,HIGH;...] [--project DIR]
                          [--bench] [--tune] [--materials] [--dry-run] [--engine DIR]
  toolgun import unity SOURCE [--to PROJECT|DIR] [--kind KINDS] [--search TEXT]
                          [--folder PATH] [--sort name|type|tris|size|path] [--only ID,...]
                          [--size original|4k|2k|1k|512] [--normal auto|opengl|directx|keep|flip]
                          [--tris] [--no-presets] [--threads N] [--dry-run] [--json] [--timing]
  toolgun import godot SOURCE [--to PROJECT|DIR] [--kind KINDS] [--search TEXT]
                          [--folder PATH] [--sort name|type|tris|size|path] [--only ID,...]
                          [--size original|4k|2k|1k|512] [--normal auto|opengl|directx|keep|flip]
                          [--key HEX] [--no-presets] [--threads N] [--dry-run] [--json] [--timing]
  toolgun import unreal SOURCE [--to PROJECT|DIR] [--kind KINDS] [--search TEXT]
                          [--folder PATH] [--sort name|type|tris|size|path] [--only PATH,...]
                          [--size original|4k|2k|1k|512] [--normal auto|opengl|directx|keep|flip]
                          [--engine X.Y] [--engine-dir DIR] [--aes KEY,...] [--mappings FILE.usmap]
                          [--threads N] [--dry-run] [--json] [--timing]
  toolgun anim weight MODEL [CLIPS...] [--clips A,B] [--check | --fix]
                          [--fail-on fault|warning|never] [--strength 0..1] [--load KG[@BONE] ...]
                          [--picture DIR] [--to FILE | --replace] [--overwrite] [--contract FILE.anim.json]
                          [--json] [--engine DIR] [--unit keep|m|dm|cm|mm|in]
  toolgun check MODEL.vmdl --contract FILE.json [--json] [--all] [--engine DIR]
  toolgun check [PATH] [--only KINDS] [--compile | --compile-all] [--fix KINDS|all]
                          [--dry-run] [--yes] [--undo] [--quarantine-shared] [--json] [--all]
                          [--fail-on error|warning|info|never] [--no-cache] [--threads N] [--engine DIR]
  toolgun publish status [--engine DIR] [--json]
  toolgun publish model MODEL.vmdl --org TEAM [--ident I] [--title T] [--thumbnail FILE]
                          [--license CC0|CC_BY|CC_BYSA|CC_BYNCND] [--note TEXT] [--dry-run [--offline]]
                          [--add-collision] [--add-ragdoll] [--json] [--engine DIR]
  toolgun hook [on|off] [--restart-steam]
  toolgun run -- COMMAND...
  toolgun help [COMMAND [SUB]]   The same as COMMAND SUB --help; without a command, all of this

PATH is a .sbproj file or a folder in a project; the working directory when left out.
The s&box install is the folder given with --engine, else the one chosen before,
else FACEPUNCH_ENGINE, Steam's, a running one, or one found by a search.
For Source models, extract models/ and materials/ together and open the .mdl
beside its .vvd and .dx90.vtx in rig or retarget.
--unit says what a mesh or clip file is in that does not state
it, as a glTF, a BVH and some FBXs do not. Without it a file is taken as its format has it
unless nothing is of that size, and a note says what it was taken for; keep guesses nothing.
What changes a file that exists leaves a copy beside it, FILE.DATE-TIME.bak. They are
yours: delete them when you no longer need them.

rig fits bones and a skin to a mesh. Without --to it only reports. CREATURE is auto, quadruped, winged-humanoid,
bird (includes bats), dragon, spider, insect, snake (includes worms), generic or
existing. Creature detection starts from mesh geometry without using the old
skeleton. If you know what it is, name it: auto is for when you do not. After every
creature it says which end it takes for the head, and --facing +z, -z, +x or -x says
which way the file faces when that is wrong. --picture draws the bones in the mesh, from
the front and the side with their names: look at it before you go on.
Existing instead edits the source hierarchy and joint locations, and keeps how each
joint is turned, so the source's clips still play. Both solve new weights.
A humanoid is stood up and turned to the front. If that goes wrong, --up keep
leaves it as other programs show it, with +Y up, and --up AXIS stands it on
another of those axes. --facing says which axis it then faces (+z leaves it).
--z-up writes FBX and OBJ with Z up. A file that does not state its units (a glTF is in
metres, an FBX in centimetres) is taken as it is, whatever its size up to 50 m: a note
says so over 4 m. Only past that, or for a person under 10 cm, is it taken to be in another
unit, which a note says too. --unit says what it is in, and --unit keep that it is right. Use --add-bone head=horn then --point
horn=X,Y,Z in centimetres after orientation. --add-bone neck_01/neck_02=neck_mid puts one
halfway between a bone and its child. They are done in the order given.
--save-template writes the bones as a file and --template takes them from one, for a body
like it or one you lay out yourself: {"version": 1, "profile": "bird", "bones": [{"name":
"pelvis", "parent": -1, "position": [0.5, 0.57, 0.4], "rotation": [0, 0, 0, 1]}, ...]}.
parent is the place in the list, from 0, of the bone it hangs from, which has to come
before it; -1 is for the first. position is a share of the mesh's bounds as the rig
stands: x from its right (0) to its left (1), y from the ground up, z from its rear to its
front. rotation is a quaternion x, y, z, w and may be left out.

retarget reads FILE, a rig or clip: FBX, glTF/GLB (and VRM), BVH, an s&box VMDL (with its .skel
and .anim AnimGraph2 sources), Valve DMX, Source MDL, MMD (PMX, PMD, VMD, VPD),
RenderWare (DFF, ANM, AN5) or EA ANT (CBA).

retarget map shows which bone plays each humanoid role, the preset used and the body
profile, and with --target whether the motion fits that model.

retarget check lists each mesh part's material and textures, found or not, and
whether skinning deforms it at rest.

retarget export makes a new s&box model of a file's mesh, materials, textures,
skeleton and clips (all, or those --clips names); --trim keeps frames A to B of a
clip, --cut removes them. --preset builds an AnimGraph2 graph on the original
rig, including its skeleton, clips and GUIDs. Use --slot walk=Walking to override
a match. --attach hat:Head places a socket; --bodygroup ears=Upright,Folded,-
selects between named meshes (first is the default, - hides the group).
--material Coat=materials/coat.vmat reuses a project material and its shader.
--material-group winter=Coat:Snow changes a material by name. Repeat any of
these five options. --sway adds loose-bone physics and --fit-collision fits
a single convex hull for picking. --dry-run validates without writing.

retarget append adds one clip to a model that exists:
a taken name gets a numbered suffix, the model is backed up first and nothing in it
changes unless --replace names the clip to swap. Both read the model back after.

retarget marks each clip append and convert write as s&box's stock clips are: an AE_FOOTSTEP
event where each foot comes down (found on the clip as written; --no-footsteps
leaves them out), the AnimGraph2 clip's foot-down markers, looping when the clip goes
on from its last pose into its first (one move out of a stance and back, as a punch, does
not) or as "loops" in the NAME.anim.json beside the model says, and --loop on or off over
both, and motion extracted from the hips along the ground when the
clip travels (--no-motion-extraction leaves the motion in the clip).

retarget convert retargets FILE's clips (all, or those named) onto an s&box
armature and writes them as a new VMDL of that armature (--to) or adds them to one
(--append), the same way as append, then times each clip and reads the model back.
--target is a VMDL file or an install asset path (models/citizen_human/human.vmdl).
FILE may also be a folder or a glob, and several may be given: all go into one model.
After the retarget, --trim keeps frames A to B of a clip, --cut removes them and
--split cuts it into pieces named NAME. --speed plays each clip X times faster,
--reverse backwards, and --fps writes N frames a second (the clip's own by default).
--root-motion keeps the hips' travel in the clip (keep), takes it out and keeps the
stride's sway (in-place), keeps it for s&box to extract from the hips (extract), or
extracts it when the clip travels (auto). --loop on loops every clip, its end blended
into its start over --loop-blend seconds (0.25); auto loops a clip that goes on from its
end into its beginning, or what the model's NAME.anim.json says.
--ground off leaves a clip that floats or sinks as it is. --reduce drops the keys a
blend of their neighbours gives within 0.1 degrees and 0.0002 of the height, or
DEGREES,SHARE. --names motion names each clip without a name by its motion, as stock
clips are named (Walk_N, Run_E, Idle), instead of by its source. --graph writes a
starter AnimGraph2 graph beside the model (idle, walk and run blended by ground
speed); --report json prints the report as JSON.
A clip for the same body (the same bones in the same places, and the same skin where FILE
has any) is copied as it is: it is not put on the ground, and no step mends it.
--passes picks the steps to run (baseline,contacts,proxies,patch,penetration,check), on
the same body too;
--penetration picks step 5: legacy (the sphere-proxy post-pass, the default) or guard
(Retarget Guard's smooth vertex-level solve on the target's skin, which leaves deep
conflicts partly in);
--proportion-trick (on by default) keeps the target's own posture for the parts
--natural lists (shoulders,neck,head,feet): they move as much as the source's do
instead of pointing where the source's point. --proportion-trick source (or
--proportion-trick-source) uses the Source engine method instead of copying clips:
FILE is an s&box model (Citizen's citizen.vmdl), the new model pulls in its animation
list, referencing its animation files, and plays every sequence with the target's own
proportions through a "proportions" delta (the target's bone offsets on the source's
rest) against a "reference" clip (the source's rest), layered onto each sequence.
When the skeletons differ (other bone names, a turned rest, other units) every clip
is retargeted and written instead, and a note says so.
--additive also writes <clip>_delta beside each clip: the clip minus its first
frame, the model's rest pose, or frame FRAME of sequence CLIP, as stock _delta clips
are (an AnimSubtract; for AnimGraph2, an additive .anim). --mirror also writes
<clip>_mirror: left and right swapped through the mapping and body profile (any
rig), root motion and footsteps mirrored.
When the source's limbs do not match the target's (a humanoid onto a dog), or with
--mode patch, convert rebuilds the motion from clips on the target by patch matching:
--examples names them (the target's own clips by default), --pair adds bone pairs to
those found from the mapping and body profiles, --unpair leaves target bones out of the
found pairs, and --patch-* set the window length
(11 frames), stride (1), rounds (3), weights (0.85,0.15), noise (1), seed (1), how much
the hips' velocity and turn count (1, 1), the reference pose (mean), how close a clip's
ends must be to loop (2 steps) and the search threads (all cores).
--reach (or any reach flag) adds limb reach after the baseline, as the Toyxyz Blender
Retargeter solves it, for two humanoids: the hips travel by the ratio of leg spans
(--travel proportional) or the source's distance in metres (source), times
--travel-multiplier, raised --hip-offset metres; each ankle follows the source's path
scaled to the target (--foot-reach POSITION,ROTATION from 0 to 1; 1,1 by default) by
damped steps that keep the FK posture (--ankle-solver staged) or the two-bone fit
(guided), --knee-extension (0.7) easing into a straight leg and --knee-bend (0.6)
following the source's bend in the air; heel and ball markers stay above each floor
(--source-floor/--target-floor: under the soles at rest, or the origin plane; raised
--*-floor-offset metres; markers moved by --heel-marker/--ball-marker metres),
--foot-stiffness below 1 laying the sole flat; each wrist follows the source's
(--hand-reach, 0 by default) relative to the chest or along the scaled path
(--hand-mode calibrated); --reach-strength blends the result with the baseline.

retarget mirror writes one clip's mirror, as --mirror of convert does.

retarget mapping-export writes the mappings of two rigs (as convert maps them, or by
--preset and --target-preset) as a Toyxyz Blender Retargeter bone mapping file, for
its Import.

retarget mapping-import reads such a file onto two rigs and saves each side as a
user preset, "NAME source" and "NAME target" (retarget presets lists their names).

retarget smart-port brings a model's animation setup to another character as a new
model, DIR/NAME.vmdl in the target's project, with its data in DIR/NAME_smart_port;
neither model is changed and nothing is overwritten. Setup also accepts a skinned
file such as FBX or GLB: use an absolute --to folder inside the project's Assets
when the character is outside the project. The source (an asset path such
as models/citizen/citizen.vmdl, or a model file) is read from its compiled files; its
clips are retargeted onto the target's skeleton when the two differ. --mode setup
(the default) gives the target the source's animations, events, rig settings, graph
(its subgraphs copied where they name renamed bones), attachments, IK targets and
constraints, keeping the target's mesh, materials and collision; --keep keeps the
target's own entries of those lists (GameDataList, BoneMarkupList, ...). --mode add
keeps the target's animations and graph as the default and adds the source's clips,
chosen through the graph parameter hr_smartport_clip (DIR/NAME_smart_port/clips.txt
lists them). --graph names the source's graph: a .vanmgrph, or an AnimGraph2 .ag
(often assigned on a renderer rather than in the model). With an AnimGraph2 source,
setup gives the target its own skeleton (.skel, with the source's bone masks), an
.anim per clip the .ag plays (read from the .anim and its take, or decoded from the
compiled .anim_c) and the .ag rebased onto them; add adds those clips too. A target
driven by AnimGraph2 (animation_graph_name) gets its .ag extended with a state
machine choosing the clips. --role names target bones for humanoid roles the mapping
misses; --root adds folders assets are looked up in. Clips are ported on as many
threads as the free memory allows; --timing prints the time of each stage.
--proportion-trick on (off by default) references the source's clips with a
proportions layer over them instead of copying them when the skeletons match.

retarget duo retargets two interacting characters together: each slot is a source
and its character (TRACK: an index or the bone at its top, for a file holding two
skeletons; two files play in sync) onto its own target (the source itself keeps its
motion). Both roots stay in one shared world: the pair's motion is scaled by
--world-scale (the mean of both root scales by default) and, with --own-offsets on,
each character's offset from the pair by its own. Both clips get one name, free in
both models (--name, else the source clip's), written into a new VMDL of each target
in DIR (--to) or added to each target (--append).
Contacts between the two are found on the source, as foot contacts are: two parts
(hands, forearms, shoulders, head, torso) whose surfaces come within --contact-near
(0.04 of the height) moving against each other slower than --contact-speed (0.6
heights a second), or within --contact-touch (0.005) at any speed; gaps of
--contact-fill seconds (0.1) are filled and contacts under --contact-min (0.05) dropped.
Each contact's two parts then meet at one point, shifted towards the character with less
reach left, so they keep the source's gap surface to surface; the goals blend in and
out over --point-blend seconds (0.15). Each character reaches with its arm (from the
chest, --ik-iterations of Unreal's full-body IK, at most --max-reach of its length) and,
for a goal still missed by --reach-tolerance of the height, leans its spine (up to
--max-lean degrees) and bends its knees (--max-crouch of its height), then shifts its
hips along the ground (--max-shift) with its feet held; a head or torso gives
--trunk-reach of the height. The goals are held again after steps 3-5 (--hold), and a
hand inside the other character past the source's own overlap (--separate-tolerance of
the height) is pushed out to its surface, --separate-rounds times (2).
--mode mesh meets sustained contact (a hug, a carry) over an interaction mesh instead:
each frame both characters' joints are tetrahedralised (Delaunay) on the source and new
positions minimise the change of each joint's offset from its neighbours (--mesh-laplacian),
the bones' lengths, grown from the source's to the target's (--mesh-bones), the arms'
meeting points (--mesh-goals), limbs out of the other (--mesh-collision), the trunk over
the feet (--mesh-balance) and the acceleration of the change (--mesh-acceleration, 0.2),
the feet pinned; keyframes every --key-spacing frames (8) first, then each window
between them, on --mesh-threads (all cores); rotations are rebuilt from the positions.
--mode auto (the default) meets a clip's contacts at points when they are few and short
(at most --point-max-contacts, 4, each at most --point-max-seconds, 1.5, together on at
most --point-max-share, 0.35, of the frames) and over the mesh otherwise.

retarget fit moves what a clip's hands and feet hold to another height: a vault to a
higher rail, a climb to other rungs, a pull-up to a lower ledge. WHAT is hands, feet,
a limb (hand-left, foot-front-right) or a bone of it. KIND@HEIGHT, in metres or with
cm or in behind it, is rail@1.2 (an edge that is held, stepped on or gone over),
ledge@0.8 (a surface from above), rung@0.3 (a ladder: each hold on the nearest rung,
rung@0.3+0.15 with the lowest at 0.15) or floor@0. The holds are found in the clip,
where a hand or foot is still against the world or goes by with a moving ladder;
rail@1.0:1.2 says that what is held was drawn at 1.0. Hands and feet on the same thing
go along, feet on the floor stay, the body's path is drawn along smoothly and passes
the edge as it did. A climb that loops goes faster or slower, to end on a rung. A
limb that cannot reach is named with how much it is short, and that clip, or one with
a new fault, is not made without --force. New clips are NAME_fitted, in a new file
beside the model (--to: .dmx, .fbx, .glb, .gltf, .bvh), or in the model itself with
--to MODEL.vmdl, backed up first, in place of those it made there before. --replace puts
each in the place of the drawn clip in the model: its name, loop setting and events stay.

arm retargets first-person hand and arm animation (the Arm Retargeter, a port of
sbox-humanoid-hand-retargeter) from an FBX's takes or a weapon model's sequences onto
the s&box Human or Citizen FPS arms, a model or custom hands from an FBX. inspect lists
a source's clips, its graph system and the hands found (wrists, arm joints, every
digit's joints, metacarpal and tip; what needs review and why); --target reads a
target as its import compiles it. map does the same for one rig and, with --mapping
(the hands named by bones, as inspect --json gives them) and --palm (forward and
dorsal directions for a palm the geometry cannot place), corrects it; --save keeps it
for every rig with the same bones. convert bakes the clips onto the target and writes,
in the project's Assets, a hands model (--to, models/hand_retargeter/retargeted_hands.vmdl
by default, or an existing one, backed up first) with the clips, a bind pose and a hands
graph, and for each weapon model among the sources an owner model, graph and prefab
under <model>_weapons/: a weapon with a graph (its model's, or --graph when a prefab
assigns it) gets its graph copied onto an owner whose clips carry the weapon and the
retargeted arms, with IK holding each hand on its grip through blends; one without gets
a generated Idle/Fire/Reload/Deploy/Holster graph (AnimGraph2 when a weapon or the
target uses it, or --graph-system). The prefab bonemerges the target hands onto the
owner with stock components: parent it under the camera and set b_attack, b_reload,
b_empty, b_deploy and b_holster from game code (AnimGraph2 does not clear them).
Gameplay (ammo, fire, damage, field of view, third-person hold type) is not made.
--no-ik, --no-travel, --no-travel-scale and --no-grip turn off the arm IK, wrist
travel, its scaling and the weapon grip; --dry-run bakes without writing. api runs
the library's JSON requests (inspectSource, inspectTarget, convert); mano retargets
a MANO hand pose onto a rig's hand.

character makes a mesh into a character that plays your clips: it rigs the mesh,
copies a face from HEAD, adds the ragdoll, captures the videos, puts every clip on the
character with loops and footsteps, adds sway, and checks each clip at the end
(exit 1 when one has a fault, 3 when it could not finish). It is rig, face transfer,
ragdoll, mocap, retarget convert, sway and anim check in a row. Without --profile a
person is rigged as human-male and anything else as auto. All that can be looked at is
looked at before the first step. When a step fails, what is done stays: mend what it
names and run the same command again, and it goes on from that step.
--dry-run prints the steps and what the licence of each model it uses allows.

hold puts an item into the hands of a character in a motion, as the window Movie Maker
does. hold item reads a model once and writes what is known of it: what it is, where the
hands go and where it is used (--use, --type and --action say so when that is found
wrong). hold start puts a motion, or --from to --until of it, into a FOLDER to work in,
and a character of the movie in s&box has such a folder already. hold fit finds when the
item is held and used, closes the hands around it and writes that into the FOLDER;
--action says what the character does with it, and --round turns the item the other way
round. hold save writes the result as an animation with a bone that carries the item.
hold keep saves the hands as they are set in the FOLDER with the item, for every
character; --item 2 is the second item there. hold send puts a clip onto a character of
the movie that is open in s&box, at the playhead: press Apply there. --character names it
when the movie has more than one. hold clean takes sliding feet (--feet) and shaking
(--calm) out of the motion of a character of the movie, by its FOLDER; 0 takes nothing,
1 takes the most, and both are 0.5 when left out.

guide prints the order of work for a whole new creature or person, and what each
step has to reach: for an agent, or anybody, who is asked for more than one tool.

anim check looks through a model's clips for what an eye would stop at: bones that
tremble, jolt or turn over from one frame to the next, feet that slide, float or twist while they stand, skin under the
floor, limbs in each other or in the body (between frames too), loops that do not
meet, and clips that begin or end in no other clip's pose. CLIPS are files or
folders with more clips for the same skeleton: then those are checked and not the
model's own. Limits follow the model's own size.
A small fault is a warning, a clear one fails: exit 1 (--fail-on warning: both,
never: neither). Exit 3 is a model or clip that could not be read.
--save-contract writes NAME.anim.json beside the model (or the --contract file) with
the feet, hands and clips as found; what the file says already stays as it is, your comments too, and only
what it lacks is added, with a copy of it as it was beside it; a model without clips gets the rest. Correct it there: "feet" and "hands" (bones), "weight_kg",
"inside" (pairs of parts that may touch), "limits" (shake_mm, jolt_mm, flip_deg, slide_mm,
float_mm, twist_deg, floor_mm, through_mm, seam_mm, join_mm: a limit you set is
exact) and per clip "loops", "starts" and "ends" (the clip it joins, or free),
"uneven" (it stands on stairs or a ledge) and "ignore". "limbs" has each limb by its
first bone, with the "name" and "role" that body and gibs go by. It is read on every check,
and what it names that the model does not have is noted. A clip that loops in the model
and not in the file, or the other way round, is a warning.
--prove spoils the clips in memory, one fault at a time, and fails when one is not
found.

anim duo looks at two bodies in one clip, each a model with a clip of its own, played
in one place as retarget duo writes them: at the same spot, or B moved by --offset
(metres and degrees about up). --clips names A's clip and B's, or a file that holds
one; one MODEL alone holds both. --check (the default) finds hands on the other body
that are off it or slip along it, and any part of one in the other, between frames
too, with who, where, when and by how much, and exits 1. Hands on the other are
found where they are near it and go along with it; --contact hand-right=hand-left
says so for the whole clip (b:hand-left=trunk for B's hand on A), which two bodies of
different sizes need. --fix brings hands back onto the other's surface and parts the
bodies, smoothly, with the feet where they stand, into NAME_mended files beside the
models (--to-a, --to-b; a model's own .vmdl adds the clip there, backed up first, or
puts it in place of the one it made there before; --replace puts it in place of the drawn
one, whose name, loop setting and events stay). Of two clips of different lengths the
longer keeps its end as drawn. What cannot be mended is named and left, and the exit is
1, as it is when a mended body has a fault of its own it had not; it is 3 when it could
not look or write.

ragdoll fits physics bodies, joints and hitboxes to a rigged model (a VMDL, FBX,
glTF/GLB or DMX) so it can ragdoll and take damage. Each body is a capsule (a box
where that holds the skin in less room) on a bone, fitted to the vertices that bone
carries most: along the limb, or the skin's main axis, wide enough for --percentile
of them (0.7). Its mass is the room it fills (shared room counted once) times
--density (900 kg/m3, s&box's flesh) or a share of --mass. At the default density a
humanoid weighs what a person of its height does (70 kg at 1.75 m scaled by the cube
of the height, 0.75 to 1.2 times that), as armour, gear and loose clothes take room
but weigh less than flesh. A mesh held whole by a bone below a hand or foot (a
weapon slot) is a prop and left out. A humanoid (found by the retargeter's mapping;
--mode) gets the s&box Human's
bodies, joints and limits by role (--reference citizen takes the Citizen's), read
from the install: cones for the spine, neck, shoulders, hips, wrists and ankles,
hinges for elbows and knees; and hitboxes tagged as the Human's are (head, chest,
stomach, arm left upper, ...). Other rigs get a body per bone carrying enough skin,
joined in chains. The nodes go into the model's own VMDL as ModelDoc writes them
(PhysicsShapeList, PhysicsJointList, PhysicsBodyMarkupList, HitboxSetList; --lists
picks them), the model backed up first and nothing else in it changed, or with --to
into a new VMDL that pulls the model in as a prefab. A mesh file needs --to: a new
model is made of it with its materials and textures. --edit scales a body (radius,
length), sets its mass in kg, its joint's limits in degrees (swing, twist, flex) or
its surface; --compare sets the result beside the model's own ragdoll without writing.
--surface sets what every body and hitbox is made of (flesh, metal, wood, ...), which
decides impact sounds and effects; without it each bone keeps the surface the model
gives it, else flesh. --hitbox changes one hitbox by its name (HB_head): radius and
length as factors, move, start and end in centimetres FORWARD/LEFT/UP (2/0/-1.5) for
all of it or one end, surface, and tags, what game code reads (tags=head helmet).
--add-hitbox makes another one on a bone, --remove-hitbox leaves one out, and
--keep-hitboxes takes the model's own hitboxes in place of fitted ones. It warns of
bodies the model has with a linear_damping over 0.5, which slows them against the world.

body gives a creature or a person its whole body in one go: the ragdoll, then the
pieces of gibs with a cut at every limb (--gibs off leaves them out), then sway for
what dangles (--sway on). It finds the limbs of any creature and names them: head,
front-left leg, left claw, right wing, left antenna, tail; three pairs of legs and more
are numbered from the front, leg-2-right. Hips and
shoulders get cones, knees and other middle joints bend one way from straight, tails
and long necks hang loose, and how far is measured from the rest pose and the model's
own clips.
--mass is the whole body's. Without it, or "weight_kg" in NAME.anim.json, a creature gets
what flesh of its size weighs, and one with wings half of that: a guess. --picture draws
the bodies in the mesh. Its prefab leaves it limp when it dies, and breaks it apart only
at an explosion or a very hard hit (Break on the Gibs component).
NAME.limbs.json beside the model
tells a game each limb's name, role, side, bones, length, mass, gib part and bodies
(its name is in lower case, as s&box asks for it); ToolgunLimbs.cs, added to the
project, reads it. Cuts drawn or changed in Gibs stay: only a limb without one gets a
new one. --limbs-only writes only that list.
To correct a limb, write "limbs": {"BONE": {"name": "left claw", "role": "arm"}} into
NAME.anim.json beside the model (roles: head, arm, leg, wing, antenna, tail, other) and
run it again. The model and its cuts are backed up once, and nothing is written when a
step fails.
With --to, or for a mesh file, a new model is made and the original stays as it is.

walk makes a walk for any model with legs: two, four, six, eight, an odd number, or
with one missing. --speed is in metres a second; without it the speed suits the legs.
Each foot stays where it is put until it lifts, and the body goes over the feet that
stand. --gait auto takes the gait for the speed; too fast for the legs, it says how fast
they go. --step-height, --stride, --bob and --lean are times what it does by itself
(1), --turn walks a curve to the left (or right, below 0). --as clip (the default) adds
a looping animation with footsteps to a .vmdl, which is backed up first (again, it takes
the place of the one made before, never of a clip of yours), or writes --to
a new .vmdl, or a clip alone as .fbx, .glb, .gltf, .bvh or .dmx. It walks in place;
--root-motion extract moves it and has ModelDoc take the motion out, as a curve always
does, and keep leaves it in. --as live writes NAME.walk beside the .vmdl and adds the
Walk component (ToolgunWalk) to its project: put it on the object, and its feet step as
the object moves, on slopes, stairs and moving platforms. Legs not found, or taken for
arms, are named under feet in NAME.anim.json (toolgun anim check --save-contract).

sway makes a rigged model's tail, hair, skirt and other loose parts move on their
own on a bone-merged child renderer in s&box. It finds loose chains on creatures,
props and humanoids, and takes each for what its
name or its place says: hair from the head, a tail behind the hips, a ring of chains
around the hips as a skirt, a short chain on the chest as a bounce. A chain that
says nothing is listed switched off. Each bone of a swayed chain gets a physics body
(a capsule as thick as the skin around it) held to the body before it by a soft
weld, a spring that returns it to its pose, softer towards the chain's end and
slower for a longer chain: what s&box's own hair is made of. The chain's first bone
is held to the bone it hangs from, which gets a small body of its own if a ragdoll
has none there. A flap or a skirt beside legs without
bodies gets small, weightless ones to lie on, and so does a wire, hair, a ribbon, a
charm or a flap on a back or chest without. --set changes a chain by its first
bone's name: a preset (off, tail, hair, ears, bounce, skirt, fluff, ribbon, charm,
whisker, antenna, wingtip, tentacle, flap, wire), stiffness (swings a second)
and damping (1 settles without swinging past). flap brings a hinge that opens away
from the body and wire a loose conical, unless the chain's joint was set before; a
bone no chain starts with becomes a chain of its own. joint= says what holds its
bones: weld (the default), conical (swing=, twist= in degrees), revolute (a hinge:
min=, max= in degrees), spherical (hangs loose), prismatic (slides: min=, max= in
centimetres, seen only in a ragdoll) or null (nothing holds it). axis=side, front,
bone or width (across a flat chain's own width, where that is neither of the
body's) is the way a revolute or prismatic moves; spring=off lets a conical,
revolute or prismatic hang loose. end=BONE fastens the chain's far end to a second
bone, a hose's or a strap's (end=off lets it go). The nodes go into a "Loose_bones"
folder in the model's PhysicsShapeList, PhysicsJointList and PhysicsBodyMarkupList,
the model backed up first; a ragdoll's body on a swayed bone makes way, and nothing
else in it changes. Run again, it starts from
what the model has. --clear takes them all out again. A mesh file needs --to: a new model is made of it with its
materials and textures. s&box simulates these
bones when the model is worn on another (hair, clothing) and when it ragdolls.

lod makes levels of detail and collision for any model (a VMDL, FBX, glTF/GLB, OBJ
or DMX). Each level keeps a share of the triangles (--levels, 0.5,0.25,0.12): edges
are collapsed by their quadric error onto vertices that exist, so UVs, normals,
colours and skin weights stay as they were, and UV seams, hard edges, material
borders and open borders are kept. A level switches in at --thresholds (ModelDoc's
switch_threshold), by default where its error covers --pixel-error pixels (1).
--max-error stops a level before it moves the surface more than PERCENT of the
model's size (2; 0 for no limit), and a level that saves under a tenth of the
triangles of the one before is left out. Collision (--collision) is convex hulls
split by V-HACD 4 (at most --hulls, 16, of --hull-vertices, 32, each; a model that
fills its convex hull to within 10% gets that one hull, or a box), one hull,
a box, a sphere or a capsule. A model that has collision keeps it unless one is
asked for; one with a ragdoll, joints or a skin keeps it even then, unless
--replace-ragdoll says to write over it. Each
shape's surface is guessed from the materials it covers (--surface sets one for
all). The levels are written as DMX files beside the model (made again, into those they
were in, unless another model uses one or somebody changed it) and listed in its
LODGroupList, the shapes in its PhysicsShapeList, the model backed up first and
nothing else in it changed, or with --to into a new VMDL that pulls the model
in. A mesh file needs --to.

collide check says how far the collision of a model, or of every model in a folder
or project, is off what it draws: how far a shape reaches into open air (air somebody
can get to, not inside the mesh or closed off by it), how much of the surface lies
farther than the limit outside every shape, and where the worst place is. The worst
come first. --within sets the limit in centimetres; without it each model gets its
own by its size (2 for an ordinary prop). It exits with 1 when a model is over the
limit: a shape reaches farther, or over 1% of the surface is bare; with 3 when it could
not look. Ragdolls are listed, not measured. collide fit makes convex hulls that stay within the limit: the
mesh is taken apart into its loose parts, hollow parts are cut until none is, and
hulls are joined again where that takes in no open air. Each has at most 18 corners,
as s&box moves the corners of hulls with many, and thin things get some thickness.
--max-hulls (128) caps them; with too few the limit cannot be held, which is said.
New hulls take the surface, tags and bone of the shapes they replace; those with a
word of --keep in their name stay as they are, and so does the whole of a prefab one of
them is in. Collision that is within the limit already is left alone, unless --force
makes it anew or --to, --surface or --max-hulls asks for something else than it is. The model is backed up first; one with
a ragdoll, joints or a skin is left alone. The same fit is lod --collision follow,
with --within, --hulls and --keep.

weapon --attach fits attachments to a gun: red-dot, scope, silencer, muzzle-brake, foregrip,
laser, flashlight, extended-mag, or model files, each with an optional place after a colon
(sight, muzzle, underbarrel, side, magazine) and :off for one that is only swapped in later.
--attach-set sets them, PART:NAME=VALUE,...;PART:...: x, y, z, pitch, yaw, roll, scale, aim,
color, effect, zoom, damage, range, spread, bloom, delay, clip, reload, deploy (percent), and
sound (a file heard for the gun's shots). A sight with scope=lens shows its picture in its own
lens: lens (a model file for the glass), lens-x, lens-y, lens-z, lens-size, reticle (standard,
dot, cross, mil-dots, circle, chevron or an image file), reticle-size, reticle-line, rim (0 to
2), tint, night (off, green, white, amber, own or an image of a ramp from dark to bright),
night-color, night-brightness, night-contrast and night-grain.

weapon --sounds chooses what is heard: fire, swing, reload, mag-out, mag-in, bolt, round,
dry, draw, and for throwables pin, throw, bounce and blast, each a file or several that take
turns, off, or auto for the ones beside the weapon that are named after it. The parts of a
reload are heard where its clip moves them. --flash and --shells change the muzzle flash and
the casings, --eject where they come out, --blast a throwable's explosion.
--type throwable bakes a weapon to throw: --throw explode bounces until its fuse runs out,
burn breaks and burns where it lands, stick stays in what it hits to be picked up again.
--skins gives a weapon other looks to change between in the game: NAME=SOURCE, an image or a
folder of images named after its materials, with tint=R G B (0 to 1), material=NAME to change
one alone, and first for the one it starts with.

convert writes an FBX, BVH, glTF, GLB or MikuMikuDance file (.pmx, .pmd, .vmd) as an FBX,
glTF, GLB or BVH: skeleton, clips, meshes, skin weights, morphs, materials and textures,
as far as the new format holds them, and lists what it leaves out. A .vmd motion has no
skeleton: its .pmx or .pmd is the one beside it, or --model. A BVH holds one motion, so
several clips are a file each; --split-clips does so in the other formats, too. --clips
takes only those named. --animation-only leaves out the meshes and all that is on them, and
keeps the skeleton and the clips.

motionbricks clip (disabled) writes a person's motion (FBX, BVH, glTF, GLB, VRM, MMD, VMDL) as a
.clip.json on the skeleton MotionBricks uses, for a pose in the Motion editor. --clip
takes one of several clips by its name; the first is taken without it.

gibs cuts a prop or a character (a VMDL, FBX, glTF/GLB, OBJ or DMX) into closed
pieces. A prop's are dropped by s&box's Prop component when its health runs out. A
character is cut at its joints, --limbs 0 to 3 for how many of them, and comes apart
through the ToolgunGibs component, which is written into the project's Code: a limb
falls off where it is shot and all of it when it dies, in the pose it is in. --slices
cuts at chosen places (NAME|X,Y,Z|FACING|ALONG|REACH,REACH|BONE|ON, with ; between, a
reach of 0 for all the way, ON a point of the only part it cuts) and --choices gives the part at a point its own way of
breaking (X,Y,Z|STYLE|PIECES|INSIDE|SURFACE): the window writes both for you, see
Copy command there. --style cuts breaks only at those cuts, more --pieces than that
into chunks. --for says which of the two it is when the guess is wrong. --style
glass cracks out from --impact, wood splits along --grain, stone breaks into chunks,
metal into a few plates, parts takes the model's own separate parts as they are, and
auto picks one by the materials and says why. --parts on cuts each separate part by
itself. --pieces is how many are aimed for, --variation how much their sizes differ;
one shorter than --smallest is joined to a neighbour. --seed changes the cut. Lengths
are inches in the model's space, Z up. The cuts get an --inside: made to match (auto),
flesh, machine, clean (no blood), wood, stone and so on, the outside material, or a
.vmat or picture of your own, --rough and --detail make them uneven. An open
part is closed or, as a sheet, given --thickness (--openings); --wall cuts solid parts
as hollow. Each piece gets up to --hulls convex hulls, a --surface and a mass by its
volume, --mass for all together. --health, --impact-speed (inches a second) and
--impact-damage say what breaks it; --explosive and --blast-* make it explode. Pieces
fade after --fade seconds (0 for never); those under --local-below are made on each
player's own machine and cost no network. --second N lets pieces over --second-share
percent of the model break again into N. A --preset fills in these settings; flags
after it change them. The pieces go into a gibs folder beside the model, its health and
their list into the VMDL (backed up first, nothing else in it changed) or, with --to,
a new one, and a prefab with the prop beside it. The settings are kept in
NAME.breakable.json: run again, it starts from them (--reset does not) and replaces
the pieces of the last time. A mesh file needs --to. --picture draws the pieces pulled apart.
--pieces-only writes the pieces alone, a prop's or a character's: each a model with its mesh, collision and mass in the
gibs folder, and the materials they need. The model stays as it is, --to only names them
(NEW.vmdl is not written), and there is no component, prefab or settings file, unless
--keep-settings asks for the last. Run again, it replaces its own pieces.

face copies facial expressions, visemes and blend shapes from a head that has
them (SOURCE: FBX, glTF/GLB, VRM, DMX, an s&box model, or citizen for the
install's Citizen) onto one that has not (TARGET: a head, or a whole character,
as FBX, glTF/GLB, VRM or DMX, or an s&box model made of one such file, which is
read instead), by deformation transfer (Sumner and Popovic 2004).
The heads are matched by markers found on their geometry (eye corners, nose tip,
mouth corners, lips, chin, ears), or placed by hand in a --markers file
(--save-markers writes the ones used, to edit), then the source is fitted onto
the target by non-rigid ICP. Each source triangle's deformation is carried onto
the target triangles under it by one sparse least-squares solve, factored once
for every shape. Eyes turn as the source's do, lids close over eyeballs by
turning about them (painted eyes squash instead), the lower teeth and tongue
follow the jaw, and lashes, brows and hair ride the skin. --source-front and
--target-front say which way a face looks when the guess is wrong (+z, -z, +x,
-x, +y, -y), --part sets what a mesh or material is (skin, eye-l, eye-r,
teeth-upper, teeth-lower, tongue, attached, other) and --only picks shapes. The
target is written as a new VMDL beside a DMX that holds each shape as a morph,
with its materials and textures, and viseme frames (viseme_AA ...) for s&box's
lipsync made from the source's visemes or its ARKit or VRM mouth shapes.

import unity brings Unity content into an s&box project. SOURCE is a
.unitypackage (split parts .001, .002, ... are joined), a Unity project or a
folder in its Assets, or a built game's _Data folder or asset bundles (read
through AssetRipper, downloaded on first use). Without --to it lists the
assets: type, name, triangles (with --tris), size and path, filtered by
--kind (model, prefab, scene, material, texture, animation, audio, other),
--search (name or path) and --folder. With --to (a project, or a folder in
its Assets; by default Assets/unity/<source>) it imports what the filter
shows, or the --only ids, or every model, prefab, scene and material:
models as DMX and VMDL in s&box's space with their materials converted
(the Material converter's rules; --size, --normal), skinning, clips cut as
the model's import settings cut them, LOD groups and mesh colliders;
prefabs and scenes as s&box prefabs and scenes with transforms, renderers,
lights (brightness in s&box's units), cameras, colliders and rigidbodies.
Components with no s&box counterpart are listed in
unity_import_report.txt. A humanoid avatar is saved as a Retargeter preset
(unity_<model>) unless --no-presets.

import godot brings a Godot 3 or 4 project (its folder or project.godot) or
an exported game (a .pck, or an executable with its pack inside; --key for
an encrypted pack) into an s&box project. Listing and filtering are as for
unity. With --to (by default Assets/godot/<source>) it imports scenes as
s&box scenes, other packed scenes as prefabs, and their models, meshes and
materials, mirroring the res:// folders: meshes and model files as DMX and
VMDL in s&box's space (skeletons, skins and clips; Godot's imported data
when the project has it, else the glTF or FBX itself), StandardMaterial3D,
ORM and shader materials through the Material converter (Godot's
compressed textures decoded: BC, ETC2, ASTC), lights, cameras, collision
shapes, bodies, GridMaps and the WorldEnvironment's sky, ambient light and
fog. Scripts and nodes with no s&box counterpart are listed in
godot_import_report.txt. A humanoid skeleton is saved as a Retargeter
preset (godot_<model>) unless --no-presets.

import unreal brings Unreal Engine content into an s&box project. SOURCE is an
Unreal project or a folder of its content (.uasset, .umap), or a cooked game's
folder, .pak or .utoc. It is read by toolgun-unreal (unreal/, built by
./build.sh unreal; it needs .NET 10). Without --to it lists the assets, filtered
as for unity (ids are package paths, /Game/Props/SM_Chair, in any case). With
--to (by default Assets/unreal/<source>) it imports static and skeletal meshes as
DMX and VMDL in s&box's space (inches, Y mirrored, characters turned to face +X)
with their levels of detail (Unreal's, or the LOD tool's for Nanite and dense
meshes) and simple collision (else a convex hull), physics assets as ragdolls,
animations as sequences of the meshes they play on, materials (an editor
material's node graph baked into textures, then the Material converter's rules)
and textures, and levels as scenes (meshes, lights, cameras, decals, and
landscapes as terrain). --engine-dir gives an engine's Engine folder for the
/Engine/ content a project uses; --engine, --aes and --mappings read cooked
games (the version, encryption keys, and a .usmap for unversioned properties).

material converts materials from other engines and formats into s&box materials
with their textures. SOURCE is a folder or pack (read recursively), a model (glTF,
GLB, FBX, OBJ with its MTL), a Unity .mat (textures found through the pack's .meta
guids; Standard, URP Lit and HDRP Lit), an Unreal material (FModel or CUE4Parse
JSON, UModel .mat) or loose images grouped into sets by their suffixes (_albedo,
_basecolor, _diffuse, _d, _normal, _n, _roughness, _r, _metallic, _m, _ao, _orm,
_arm, _mrao, _height, _emissive, _opacity and the like). Texture links that point
at another machine (C:\Users\...) are found by file name in the scanned folders.
scan lists what each material is read as. convert writes into --to (a folder in a
project's Assets, or the project: Assets/materials/<pack>) a .vmat per material
(complex, simple, glass or unlit shader, as the s&box material editor writes it),
or a .tmat (--target terrain) or .decal (--target decal), and its textures:
colour and emission in sRGB, roughness, metalness, occlusion and translucency as
grey maps, packed maps (ORM, ARM, Unity's metallic-smoothness, HDRP's mask) split,
smoothness and gloss turned into roughness, specular-glossiness converted, and
normal maps with green pointing up as s&box reads them: each one's direction is
measured from its pixels (--normal auto) or taken as given. --size shrinks textures
(Lanczos, in linear light) so the longer side is at most 4096, 2048, 1024 or 512.
A texture nothing changes is copied as it is. --models also writes a .vmdl per
model found, beside a copy of it, its materials remapped to the new ones. --set
overrides one material's target, size, normal mode or blend. normals measures
which way the green of normal maps points.

shader quality makes a shader cheaper on low video settings, as the sbox.game
tutorial "Writing shaders that respond to Quality Settings" does it by hand.
FILE is a Slang or legacy VFX .shader, or a Shader Graph (.shdrgrph, whose
saved .shader is tiered). It reads the shader and its includes and lists what
costs: sample loops and their counts, raymarch steps, blur kernels, noise
octaves, parallax steps, texture reads, optional features (static combos whose
code reads textures) and noise helpers with a cheaper twin. It writes
NAME_quality.shader (--to). Slang surfaces, post effects, graphics passes and
compute shaders use a specialized attribute. Legacy VFX uses DynamicCombo( D_NAME_QUALITY, 0..3 ), which
counts down from High so a draw nothing sets it on stays as written, and the
int attribute NameQuality, each part's count picked by tier (High as written),
or with --mode attribute one variant reading the attribute at run time. The
values per tier are in FILE's .quality sidecar, which keeps your edits when
toolgun runs again; --set changes them. The project's Code/ShaderQuality gets
NameQuality.cs: a [ConVar] name_quality with [Change] (-1 follows the video
setting, 0 to 3 forces a tier) and Apply( RenderAttributes ), which reads the
--follow setting's convars (post processing r_dof_quality, ao, texture
r_max_anisotropy, shadows, fog, water) with ConsoleSystem.GetValue; a convar
this s&box doesn't have keeps the shader at High (sbox-public has none for
fog). A post process's Render calls it (an existing component is patched, else
NameEffect.cs is written); a material shader gets a scene system. --bench
writes Editor/ShaderQuality NameQualityBench.cs: in play mode, Editor > toolgun
> Measure ... levels reads s&box's GPU profiler pass by pass over 300 frames at
each tier, without the shader and at High again, at 1920x1080, and saves each
tier's picture. toolgun finds the passes the shader changes and shows each
tier's GPU time in them with its spread, what it saves against High (or that
it saves nothing beyond the noise) and its SSIM and PSNR against High; --tune
moves the values one step by what each tier saves and how far it looks from
High. --materials points the project's .vmat files at the tiered shader.

anim film makes pictures of a model's clips (all, or those --clips names) without
an editor, a window or a graphics card: CLIPS are files or folders with more of
them, which are filmed then and not the model's own. Each clip gets an mp4 (from the front and the side at real time, a loop three
times, then --slow times slower), a sheet of stills with the time on each, and a GIF.
Neither mp4 nor GIF is over --max-mb megabytes: to be that small an mp4 gives up
quality, then size, a GIF colours, then frames, then size, and it says so. When
nothing fits it says that and exits 1. The planks lie still, so a foot that slides is seen to. The
camera goes along with a clip that travels and shows how far it went. --marks draws
what anim check finds: a ring at the bone and the finding, while it lasts. The mp4
needs ffmpeg: toolgun mocap ffmpeg brings it, or put your own on the PATH. When a
film that --only names is not made the exit is 1.

anim events finds when a clip is heard: steps (a foot comes down), land (the body
comes down after nothing touched, or drops onto itself as its legs give way) and hit (a
part that moves fast is stopped: a punch, a door that shuts), each with its time, bone
and a strength from 0 to 1 by the speed it had. What is a little too slow for a hit is
named as almost one. --write puts them into the model's VMDL, which is backed up
first: the kinds --sound names as AE_CL_PLAYSOUND at an attachment on that bone, added
where there is none, and each step without a sound of its own as an AE_FOOTSTEP. PATH is a
.sound, or a .wav in the project, which gets a .sound beside it. --add die:1.2=PATH puts
a sound at a time by hand, and writes that alone without --write. Writing again replaces
what it found before; events of your own and those put in by hand stay.

setup sets s&box up when none is found: through Steam (its native build on
Linux), or from source with --source (cloned into --folder; by default the
checkout of a source build toolgun finds, else ~/sbox-public).
With an install it puts right what keeps it from running, as doctor --fix
does. --dry-run prints the plan; --no-hook clears .NET variables from Steam's
launch options for the Windows build under Proton with env -u rather than
toolgun's run.

project move copies a project to a fast local disk (into --to, ~/sbox-projects
by default), checks the copy file by file, and leaves a link at the old path,
which every tool keeps using. The old copy stays beside the link until
--remove-old; the move prints how to undo it. It needs no root, unlike doctor
--fix's ntfs3 fix for a project on an ntfs-3g mount.

anim weight says whether a body of the model's weight could move as its clips do: what
touches the ground can only push, and off the ground the body falls at 9.81 m/s2 and keeps
its spin. It warns where more than a quarter of the weight is not carried (balance_weights
in NAME.anim.json) or a fall is more than 3 m/s2 off (fall_mps2), and says which way the
body falls, how far its weight is outside its feet, for how long and what would hold it. A
clip that never touches
the ground is left out, and so is one whose ignore has both balance and fall. All it finds
are warnings: it exits 1 for them only with --fail-on warning, and 3 when it could not
look or write. --fix moves the trunk as little
as it can until the weight is carried, over the whole clip at once: feet and hands on the
ground stay, a loop stays one, and where clips join each other their poses stay. A clip
with nothing wrong is left alone. One that would get a fault anim check did not find in it
is mended less, or left as it is with the fault named. It writes new clips and changes none, but with --replace: to
NAME_balanced beside the model, or --to a new .fbx, .glb, .gltf, .bvh or .dmx (one for each
clip). --to the .vmdl weighed adds them to it as CLIP_balanced, after a backup, in place of
those it made before, and --replace puts each in the place of the drawn clip there: its
name, loop setting and events stay. A pose that
nothing near it could hold is left and named. --strength takes part of the change, --load
adds a weight in the right hand or on a BONE, and --picture draws the path of the weight,
what stands and what is lacking, a PNG for each clip.

check MODEL.vmdl --contract FILE.json validates one model against the parameters,
attachments, materials, bounds, collision and ModelDoc rules in a JSON contract.

check looks through a project's assets for what breaks or wastes: references to
files that are not there (missing), named with other capitals (case: s&box's
resource system ignores case, a file read from code or a style on Linux does
not), absolute and Windows paths (absolute), materials whose shader is gone
(shader), files that do not parse (broken), compiled files older than their
sources (stale) or not made yet (not-compiled), and with --compile what the
engine's compiler refuses (compile-failed); textures larger than the model or
UI they are drawn on needs (oversized), kept uncompressed (uncompressed) or
without mips (no-mips), normal maps in a colour slot (normal-as-color); models
without levels of detail (no-lods) or collision (no-collision); bodies slowed
against the world by a linear_damping over 0.5, so that they stop in the air when
thrown and stay behind on a moving platform (damping; s&box's own ragdolls have
none, and the bodies sway makes are left out); scenes too
large to load fast (huge-scene); files with the same bytes (duplicate); and
assets no scene, prefab, resource, code or the project's Resources reach
(unused). References are followed through the project, its libraries, its
parent game, its cloud downloads and the install. --only looks for some kinds.
--compile compiles what is stale or not compiled first (the editor, when it has
the project open, else the install's content worker); --compile-all compiles
everything. --fix applies the fixes of the kinds named (or all) after listing
them: references repointed to the file found by name or by the CRC its
compiled file recorded, unused and duplicate files moved to the quarantine
(.toolgun/asset-check/TIME/quarantine), textures downscaled, the damping set to 0, compiles run
again, levels of detail and collision made by the LOD tool. A duplicate code
names or the project ships as a file (Resources) stays; the other copies'
references are repointed to it in the same change. Addons with no parent game
(citizen), libraries, content projects and the install's own addons lend their
files to other games, so nothing there goes to the quarantine unless
--quarantine-shared asks for it. Every change is journaled in the TIME folder;
--undo puts the last fix run back. Files read are cached in toolgun's settings
folder by size and time, so a check again reads only what changed (--no-cache
reads all). Exit codes: 0 nothing at --fail-on (error by
default) or worse, 1 something is, 2 a usage error, 3 the project could not be
read.

publish logs in to sbox.game through the running Steam client, with the Steam
library of the s&box install, as the editor does; the login stays in memory.
publish status shows the Steam name and the teams. publish model compiles what is
out of date, then sends the compiled model and every file it references (as the
editor's publisher picks them), a thumbnail (--thumbnail, cut square, else the
editor's picture of the model) and makes them the package's new version under
TEAM.IDENT (from the file's name unless --ident). --note says what changed,
--license sets the package's licence. --dry-run lists the files and which of them
the live version already has, and sends nothing. --dry-run --offline lists the
local package without Steam login or a live comparison. --add-collision fits convex hulls
to a prop without collision, --add-ragdoll fits a ragdoll to a character without
one, each into the model's VMDL (backed up first) before the files are collected.
`

main :: proc() {
	// A command runs once and exits, so everything it allocates goes in one arena
	// that the exit frees.
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) == nil {
		context.allocator = virtual.arena_allocator(&arena)
	}
	adapters.memory_return_freed()
	os.exit(run(adapters.os_services(), os.args[1:]))
}

run :: proc(s: usecases.Services, args: []string) -> int {
	if len(args) == 0 {
		fmt.eprint(USAGE)
		return EXIT_USAGE
	}
	asked = args
	s, args := s, args
	if slice.contains(UNIT_COMMANDS, args[0]) {
		problem: string
		if args, problem = unit_taken(&s, args); problem != "" {
			return usage_error(problem)
		}
	}
	if help_asked(args[1:]) && presenters.usage_known(USAGE, args[0]) {
		fmt.print(presenters.usage_of(USAGE, args[0], args[1]))
		return EXIT_OK
	}
	switch args[0] {
	case "help", "-h", "--help":
		if len(args) == 1 {
			fmt.print(USAGE)
			return EXIT_OK
		}
		asked = args[1:]
		if !presenters.usage_known(USAGE, args[1]) {
			return usage_error(unknown_word("command", args[1], presenters.usage_words(USAGE, "")))
		}
		fmt.print(presenters.usage_of(USAGE, args[1], len(args) > 2 ? args[2] : ""))
		return EXIT_OK
	case "--version":
		v := usecases.toolgun_version(s)
		fmt.println("toolgun", v == "" ? "development" : v)
		return EXIT_OK
	case "doctor":
		return doctor_command(s, args[1:])
	case "setup":
		return setup_command(s, args[1:])
	case "engine":
		return engine_command(s, args[1:])
	case "update":
		return update_command(s, args[1:])
	case "branch":
		return branch_command(s, args[1:])
	case "actionmesh":
		return actionmesh_command(s, args[1:])
	case "mocap":
		return mocap_command(s, args[1:])
	case "retarget":
		if len(args) < 2 {
			return usage_error("retarget needs a command: map, clips, check, export, append, convert, duo, fit, mirror, presets, save-preset, mapping-export, mapping-import, smart-port or stock")
		}
		switch args[1] {
		case "map":
			return retarget_map_command(s, args[2:])
		case "clips":
			return retarget_clips_command(s, args[2:])
		case "check":
			return retarget_check_command(s, args[2:])
		case "export":
			return retarget_export_command(s, args[2:])
		case "append":
			return retarget_append_command(s, args[2:])
		case "convert":
			return retarget_convert_command(s, args[2:])
		case "presets":
			return retarget_presets_command(s, args[2:])
		case "save-preset":
			return retarget_save_preset_command(s, args[2:])
		case "mapping-export":
			return retarget_mapping_export_command(s, args[2:])
		case "mapping-import":
			return retarget_mapping_import_command(s, args[2:])
		case "mirror":
			return retarget_mirror_command(s, args[2:])
		case "duo":
			return retarget_duo_command(s, args[2:])
		case "fit":
			return retarget_fit_command(s, args[2:])
		case "smart-port":
			return retarget_smartport_command(s, args[2:])
		case "stock":
			return retarget_stock_command(s, args[2:])
		}
		return unknown_command(args[1])
	case "rig":
		return rig_command(s, args[1:])
	case "arm":
		return arm_command(s, args[1:])
	case "hold":
		return hold_command(s, args[1:])
	case "weapon":
		return weapon_command(s, args[1:])
	case "shader":
		return shader_command(s, args[1:])
	case "material":
		return material_command(s, args[1:])
	case "character":
		return character_command(s, args[1:])
	case "guide":
		return guide_command(args[1:])
	case "anim":
		return anim_command(s, args[1:])
	case "ragdoll":
		return ragdoll_command(s, args[1:])
	case "body":
		return body_command(s, args[1:])
	case "walk":
		return walk_command(s, args[1:])
	case "sway":
		return sway_command(s, args[1:])
	case "lod":
		return lod_command(s, args[1:])
	case "collide":
		if len(args) < 2 {
			return usage_error("collide needs a command: check or fit")
		}
		switch args[1] {
		case "check":
			return collide_check_command(s, args[2:])
		case "fit":
			return collide_fit_command(s, args[2:])
		}
		return unknown_command(args[1])
	case "motionbricks":
		return presenters.MOTIONBRICKS ? motionbricks_command(s, args[1:]) : usage_error(presenters.MOTIONBRICKS_DISABLED)
	case "convert":
		return convert_command(s, args[1:])
	case "gibs":
		return gibs_command(s, args[1:])
	case "check":
		return check_command(s, args[1:])
	case "face":
		return face_command(s, args[1:])
	case "import":
		return import_command(s, args[1:])
	case "publish":
		return publish_command(s, args[1:])
	case "hook":
		return hook_command(s, args[1:])
	case "run":
		return run_command(s, args[1:])
	case "project":
		if len(args) < 2 {
			return usage_error("project needs a command: info, check, list, open, templates, new or move")
		}
		switch args[1] {
		case "info":
			return project_info_command(s, args[2:])
		case "check":
			return project_check_command(s, args[2:])
		case "list":
			return project_list_command(s, args[2:])
		case "open":
			return project_open_command(s, args[2:])
		case "templates":
			return project_templates_command(s, args[2:])
		case "new":
			return project_new_command(s, args[2:])
		case "move":
			return project_move_command(s, args[2:])
		}
		return unknown_command(args[1])
	}
	return usage_error(unknown_word("command", args[0], presenters.usage_words(USAGE, "")))
}

// The commands that read meshes or clips of files that may not state their units.
@(private = "file")
UNIT_COMMANDS :: []string{"anim", "body", "character", "collide", "convert", "face", "gibs", "lod", "ragdoll", "retarget", "rig", "sway", "walk"}

// Takes --unit out of the arguments and into s, for everything the command opens.
@(private = "file")
unit_taken :: proc(s: ^usecases.Services, args: []string) -> (left: []string, problem: string) {
	kept := make([dynamic]string, 0, len(args))
	for i := 0; i < len(args); i += 1 {
		name, separator, word := strings.partition(args[i], "=")
		if name != "--unit" {
			append(&kept, args[i])
			continue
		}
		if separator == "" && i + 1 < len(args) {
			i += 1
			word = args[i]
		}
		known: bool
		if s.unit, known = domain.unit_said(word); !known {
			return args, fmt.tprintf("--unit takes %s, not '%s'", domain.UNIT_WORDS, word)
		}
	}
	if s.unit != {} {
		model, other := false, false
		for arg in kept {
			extension := strings.to_lower(filepath.ext(arg), context.temp_allocator)
			model ||= extension == ".vmdl"
			other ||= slice.contains([]string{".glb", ".gltf", ".vrm", ".fbx", ".bvh", ".obj", ".dmx"}, extension) || s.files.kind(arg) == .Directory
		}
		if model && !other {
			fmt.eprintln("note: an s&box model is in inches: --unit is for mesh and clip files that do not state their units")
		}
	}
	return kept[:], ""
}

// The command line being run, for usage_error to say how its command is used.
@(private = "file")
asked: []string

// --help or -h anywhere among a command's arguments; what follows -- is
// another program's.
@(private = "file")
help_asked :: proc(args: []string) -> bool {
	for arg in args {
		switch arg {
		case "--":
			return false
		case "--help", "-h":
			return true
		}
	}
	return false
}

usage_error :: proc(message: string) -> int {
	fmt.eprintfln("toolgun: %s\n", message)
	if !presenters.usage_known(USAGE, asked[0]) {
		fmt.eprintln("toolgun help lists every command.")
		return EXIT_USAGE
	}
	sub := len(asked) > 1 ? asked[1] : ""
	fmt.eprint(presenters.usage_lines(USAGE, asked[0], sub))
	fmt.eprintfln("\n%s says more.", presenters.usage_help_command(USAGE, asked[0], sub))
	return EXIT_USAGE
}

failure :: proc(message: string) -> int {
	fmt.eprintfln("toolgun: %s", message)
	return EXIT_FAILURE
}

// failure for the commands whose exit 1 is what they found.
could_not_run :: proc(message: string) -> int {
	fmt.eprintfln("toolgun: %s", message)
	return EXIT_NOT_RUN
}

// What is said of a word that is none of a list, with the one it is nearest to;
// every lists them all after it.
unknown_word :: proc(what, word: string, among: []string, every := false) -> string {
	near := domain.nearest_word(word, among)
	hint := near == "" ? "" : fmt.tprintf(" Did you mean %s?", near)
	list := every ? fmt.tprintf(" Choose from %s.", strings.join(among, ", ", context.temp_allocator)) : ""
	return fmt.tprintf("unknown %s '%s'%s%s%s", what, word, hint != "" || every ? "." : "", hint, list)
}

// A word after a command that is none of its own.
unknown_command :: proc(word: string) -> int {
	return usage_error(unknown_word(fmt.tprintf("%s command", asked[0]), word, presenters.usage_words(USAGE, asked[0])))
}

// A mesh file is made into a new model, never written into; "" when the model
// named can be.
needs_to :: proc(s: usecases.Services, parsed: Arguments) -> string {
	model := parsed.positional[0]
	if parsed.flags["to"] != "" || strings.equal_fold(filepath.ext(model), ".vmdl") || s.files.kind(model) != .File {
		return ""
	}
	return fmt.tprintf("%s is no s&box model: add --to NEW.vmdl for the model to make of it", filepath.base(model))
}

// A command's arguments: positionals in order and --name flags.
Arguments :: struct {
	positional: [dynamic]string,
	flags:      map[string]string,
	repeated:   map[string][dynamic]string,
}

// Splits arguments, accepting the flags in allowed and at most max_positional
// positionals. Flags take a value, as --name value or --name=value; switches
// take none. others are flags the command has taken out of args itself.
parse_arguments :: proc(args: []string, allowed: []string, max_positional: int, switches: []string = nil, repeatable: []string = nil, others: []string = nil) -> (parsed: Arguments, error: string, ok: bool) {
	parsed.positional.allocator = context.temp_allocator
	parsed.flags.allocator = context.temp_allocator
	parsed.repeated.allocator = context.temp_allocator
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !strings.has_prefix(arg, "--") {
			append(&parsed.positional, arg)
			continue
		}
		name, separator, value := strings.partition(arg[2:], "=")
		is_switch, is_allowed := false, false
		for a in switches {
			is_switch ||= a == name
		}
		for a in allowed {
			is_allowed ||= a == name
		}
		multiple := false
		for a in repeatable {
			multiple ||= a == name
		}
		is_allowed ||= multiple
		if !is_switch && !is_allowed {
			known := make([dynamic]string, context.temp_allocator)
			for list in ([4][]string{allowed, switches, repeatable, others}) {
				for flag in list {
					append(&known, fmt.tprintf("--%s", flag))
				}
			}
			return parsed, unknown_word("option", fmt.tprintf("--%s", name), known[:]), false
		}
		if is_switch && separator != "" {
			return parsed, fmt.tprintf("--%s takes no value", name), false
		}
		if is_allowed {
			if separator == "" {
				if i + 1 >= len(args) || strings.has_prefix(args[i + 1], "--") {
					return parsed, fmt.tprintf("--%s needs a value", name), false
				}
				i += 1
				value = args[i]
			}
			if value == "" {
				return parsed, fmt.tprintf("--%s needs a value", name), false
			}
		}
		if multiple {
			values := parsed.repeated[name]
			values.allocator = context.temp_allocator
			append(&values, value)
			parsed.repeated[name] = values
		} else {
			parsed.flags[name] = value
		}
	}
	if len(parsed.positional) > max_positional {
		return parsed, fmt.tprintf("unexpected argument '%s'", parsed.positional[max_positional]), false
	}
	return parsed, "", true
}
