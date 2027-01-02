# Toolgun

Toolgun is a desktop toolkit for [s&box](https://sbox.game/). Rig characters, retarget animations, and prepare assets without opening the editor. Use the command line to check projects and automate batch conversions.

- [Download for Windows, Linux, or macOS](https://github.com/zeljkovranjes/toolgun/releases/latest)
- [Release notes](https://github.com/zeljkovranjes/toolgun/releases)
- [Report an issue](https://github.com/zeljkovranjes/toolgun/issues)

<details>
<summary>Screenshots</summary>

<p>
  <img src="docs/images/mocap.jpg" alt="Mocap clip editor with X Bot on the timeline and body and finger tracking setup" width="49%">
  <img src="docs/images/landmarks.jpg" alt="Rigger showing detected body landmarks on Michelle" width="49%">
</p>

<p>
  <img src="docs/images/retargeter.jpg" alt="Retargeter comparing a Mixamo dance on Michelle and X Bot" width="49%">
  <img src="docs/images/rigger.jpg" alt="Rigger with body landmarks and the bone hierarchy" width="49%">
</p>
<p>
  <img src="docs/images/stock-animations.jpg" alt="Stock animation search with a running pose in the preview" width="49%">
  <img src="docs/images/clip-editor.jpg" alt="Clip editor with the Samba Dance timeline" width="49%">
</p>
<p>
  <img src="docs/images/ragdoll.jpg" alt="Ragdoll joints and collision shapes on X Bot" width="49%">
  <img src="docs/images/lods.jpg" alt="Level-of-detail preview and collision hull on Michelle" width="49%">
</p>

</details>

## Features

- **Import:** bring in Unity, Unreal and Godot assets, convert models, animations and materials, and turn a model into a working s&box weapon with attachments.
- **Character:** rig models and add face shapes, ragdolls, sway and soft bones.
- **Animation:** retarget, edit and check animations, or capture them from video. In Movie Maker, send any animation to a character, make it hold items and look at things, and clean up its motion.
- **Model:** make LODs and collision, and break props and characters apart.
- **Finish:** check a project's assets and shaders, and publish to sbox.game.
- **Projects:** create and switch s&box projects, with their models listed in every tool.
- **Characters:** rig models and add face shapes, ragdolls, sway and soft bones.
- **Animation:** retarget and edit animations, or capture them from video.
- **Motion editor (disabled):** make characters sit, reach, do recorded moves and take hits with MotionBricks.
- **Movie Maker:** send any animation to a character, make it hold items and look at things, and clean up its motion.
- **Weapons:** turn a model into a working s&box weapon with attachments.
- **Models:** make LODs, materials and collision that follows the mesh, and break props and characters apart.
- **Import and publish:** convert files, bring in Unity, Unreal and Godot assets, and publish to sbox.game.
- **Projects:** create, check and switch s&box projects, with their models listed in every tool.

See the [docs](https://sbox.chomnr.com/toolgun) for every tool.

## Getting started

[Download Toolgun](https://github.com/zeljkovranjes/toolgun/releases/latest), extract the archive and run `toolgun-gui`.

Drop a project folder or `.sbproj` onto the launcher, or click **Tools** to open a tool directly.

When a new version is out, the bottom of the launcher shows **Update to v…**. Click it: Toolgun downloads the release, restarts and reopens. To turn off the check at startup, go to **Settings → Workspace**.

<details>
<summary>Command line and building from source</summary>

```sh
./build.sh
build/toolgun-gui
build/toolgun project new "My Cool Game" --template game.playercontroller
build/toolgun project check ./my_cool_game
build/toolgun collide check ./my_cool_game
build/toolgun collide fit ./my_cool_game/Assets/models/chair.vmdl
```

`project check` exits with code 1 if it finds a project error. Run `toolgun --help` for all commands, or `toolgun COMMAND --help` for one.

- `toolgun walk creature.vmdl --speed 1.5 --as both` adds a walk to any model with legs, as an animation and as a component that steps on real ground.
- `toolgun gibs crate.vmdl --pieces-only` writes only the broken pieces and their materials.
- `toolgun character MESH --clips FOLDER --to NEW.vmdl` rigs a mesh, puts your clips on it, adds a ragdoll and checks it all.
- `toolgun guide creature` prints the order of work for a whole new creature, `guide person` for a person.
- `toolgun anim check MODEL` finds trembling bones, sliding feet, limbs in each other and loops that do not meet.
- `toolgun retarget fit MODEL --clips Vault --contact hands=rail@1.2` takes a vault, a climb or a pull-up to another height.
- `toolgun anim duo MODEL_A MODEL_B --clips A,B` finds hands off the other body and bodies in each other; `--fix` mends them.
- `toolgun body creature.vmdl` gives any creature a ragdoll, limbs that come off and a list of its limbs for your game.
- `toolgun anim weight hero.glb --fix` moves the body over its feet where a clip is out of balance, and writes the clips to a new file.
- `toolgun check . --only damping` finds ragdoll bodies that stop in the air; `--fix damping` mends them.
- `toolgun anim film fox.vmdl --to films` films each animation: an mp4 at real time and slowly, a sheet of stills and a GIF, each under 20 MB.
- `toolgun anim events fox.vmdl --sound hit=sounds/hit.sound --write` finds footsteps, landings and hits and writes them into the model.
- `toolgun rig creature.fbx --profile existing --to creature.vmdl` keeps the file's bones and how they are turned, so its clips still play.
`project check` exits with code 1 if it finds a project error. `collide check` lists how far each model's collision is off what it draws and exits with code 1 if one is over the limit. `collide fit` makes hulls that stay within it. Run `toolgun --help` for all commands.

</details>

<details>
<summary>Third-person motion capture</summary>

1. Open **Retargeter → Mocap** and choose an MP4 or MOV showing one person.
2. Click **Download / verify models** for body and finger tracking (8.25 GB). Older installs only need WiLoR (2.6 GB).
3. Press **I** to mark the start and **O** to mark the end.
4. Choose an output folder and click **Export FBX**. Keep the `.hmotion` file to edit the clip later.

To preview it on a character, click **Send to VMDL**, choose a model in your project's `Assets` folder, then click **Play on model**.

To raise shoulders or adjust a pose, click **Open in Retargeter**, choose a target and open **Options → Adjust bones**. Select a joint, drag a ring and click **Convert** to bake the adjustments into all selected clips.

Your video stays on your computer. To add fingers to an older capture, process the original video again.

</details>

<details>
<summary>ActionMeshV2: video to animated mesh</summary>

Open **Retargeter → ActionMeshV2**. Drop an `animated.glb` from [Meta's demo](https://huggingface.co/spaces/facebook/ActionMeshV2) to export FBXs locally. No Blender, Python or GPU required. With a skinned GLB, the default exports are `animation.fbx` and the matching `mesh.fbx`. Choose **Static mesh** for geometry without bones.

To generate from video, supply at least 16 frames. Optionally add a Y-up GLB or OBJ posed like the first frame.

- **Local:** install [ActionMeshV2](https://github.com/facebookresearch/ActionMeshV2) and select its repository, Python and weights folder under **Tools & environment**. **Download / verify models** checks and repairs the 19.86 GB download. Use **Low VRAM** to offload idle models.
- **GPU:** NVIDIA CUDA or experimental AMD ROCm with a [matching PyTorch build](https://pytorch.org/get-started/locally/). Video without a supplied mesh also requires `diso` built for that GPU. On ROCm, start with a posed mesh to skip this CUDA extension.
- **Hosted:** on any OS, including macOS, install `gradio_client` in the selected Python and enable **Upload to Meta’s Hugging Face Space**. This sends the selected video and optional mesh to Meta’s demo, subject to its quota. No local weights needed.

**Skinned** approximates vertex motion with joints specific to the mesh. **Morph targets** keep exact vertex motion in the GLB. Only the optional `.blend` and MP4 outputs need Blender.

For either format, enable **Convert to Standard Rig** when generating or extracting. Use **Auto detect** for creatures or **Humanoid** for people (needs the s&box Citizen reference). `standard.fbx` combines the mesh and animation on named bones. The separate FBXs use the same fit. Check the average and worst-frame errors, then **Preview in Retargeter**. For exact surface motion, keep the original GLB.

```sh
toolgun actionmesh animated.glb --to fitted --standard-rig
toolgun actionmesh gallop.mp4 --to horse --morph --anatomy quadruped --motion --mesh
```

`--anatomy` enables `--standard-rig`. Add `--motion` or `--mesh` for separate `animation.fbx` or `mesh.fbx`. Omit `--glb-only` when exporting FBXs.

[Meta's license](https://huggingface.co/facebook/ActionMeshV2/blob/main/LICENSE.txt) limits the model and generated outputs to noncommercial research.

</details>

## Performance

Run `toolgun mocap status` to check your GPU.

- **Windows:** DirectML by default. On NVIDIA, choose **Download CUDA** (2.03 GB) to compare both on first capture. Toolgun picks CUDA only if both body models run at least 5% faster with closely matching predictions.
- **Linux:** OpenCL on supported Radeon GPUs. NVIDIA uses CUDA and asks before downloading a missing runtime (1.7 GB).
- **Mac:** Metal on Apple silicon (macOS 15+).

<details>
<summary>Benchmarks</summary>

| Tool | Task | Time |
| --- | --- | ---: |
| Rigger | Rig X Bot without existing weights and export a Human Female VMDL | 3.48 s |
| Retargeter | Transfer a 240-frame dance to that rig and export a VMDL with 14 footsteps | 0.27 s |

Median of three runs with the v0.1.9 Linux CLI on a Ryzen 9 3900X VM (16 vCPUs, 25 GB RAM).

**Mocap · WiLoR finger tracking** — same 14 frames, both hands visible. One run per build with models installed. Times include loading the hand model, not full video processing.

| Machine | v0.1.9 | v0.1.10 |
| --- | ---: | ---: |
| Linux · Ryzen 7 7800X3D, Radeon RX 9070, 32 GB RAM | 8.64 s | 3.46 s |
| macOS · Apple M1, 8 GB RAM | 25.25 s | 13.90 s |
| Linux VM · Ryzen 9 3900X, RTX 2080 Ti, 25 GB RAM | 4.37 s | 4.38 s |

All 30 finger joints moved. The largest rotation difference between builds was under 0.4° on this clip.

</details>

## License

Toolgun has no project-wide license yet. The motion capture worker is for noncommercial research and education. Model weights are not bundled. The SOMA skeleton for MotionBricks clips is adapted from [NVIDIA MotionBricks](src/domain/motion/soma.LICENSE). See the [third-party notices](mocap/Worker/THIRD_PARTY_NOTICES), [GVHMR terms](mocap/Inference/Gvhmr.LICENSE), and [SMPL-X license](https://smpl-x.is.tue.mpg.de/modellicense.html).
