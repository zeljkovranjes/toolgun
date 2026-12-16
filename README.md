# Toolgun

<img src="assets/toolgun.svg" alt="Toolgun" width="88" align="right">

Toolgun is a desktop toolkit for [s&box](https://sbox.game/). Rig characters, retarget animations, and prepare assets without opening the editor. Use the command line to check projects and automate batch conversions.

- [Download for Windows, Linux, or macOS](https://github.com/zeljkovranjes/toolgun/releases/latest)
- [Release notes](https://github.com/zeljkovranjes/toolgun/releases)
- [Report an issue](https://github.com/zeljkovranjes/toolgun/issues)

<details>
<summary>Screenshots</summary>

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

## Getting started

Extract the release archive and run `toolgun-gui`. Drop a project folder or `.sbproj` onto the launcher, or open **Rigger** or **Retargeter** directly. Use **Smart Port** to transfer an animation setup to a different character.

Rigger automatically fine-tunes body weights around shoulders, elbows, hips and knees to reduce pinching and stretching during movement. It keeps the original fit if the adjusted weights fail validation. `--exact` skips this step.

To keep an FBX's existing weights, choose **Rigger → File → Open original in Retargeter**. To save a newly generated rig despite visible stretching or skin following the wrong joint, check **Save → Ignore deformation errors**. Invalid weights and non-finite values still block export.

**Rigger → Save → Optimize mesh** (`toolgun rig … --meshopt`) uses [meshoptimizer](https://github.com/zeux/meshoptimizer) to reorder exported triangles and vertices for better GPU reuse. It does not reduce the triangle count or change skin weights. Leave it off if another tool relies on the original vertex order.

**Match profile height** (`--match-height`) scales the exported mesh and skeleton together to the height of the selected Citizen, Human Male or Human Female reference. It can shrink or enlarge a character. Leave it off to keep the original size.

<details>
<summary>Command line and building from source</summary>

```sh
./build.sh
build/toolgun-gui
build/toolgun project new "My Cool Game" --template game.playercontroller
build/toolgun project check ./my_cool_game
```

`project check` exits with code 1 if it finds a project error. Run `toolgun --help` for all commands.

</details>

<details>
<summary>Third-person motion capture</summary>

In **Retargeter → Mocap**, choose an MP4 or MOV showing one person. Toolgun uses FFmpeg on your `PATH` or downloads a [verified local copy](https://github.com/eugeneware/ffmpeg-static/releases/tag/b6.1.1) on first video use (up to 30 MB). Run `toolgun mocap ffmpeg` to prepare it before going offline. **Download / verify models** downloads about 5.7 GB, checks SHA-256 hashes, and resumes interrupted downloads. Set `HUMANOID_MOCAP_MODELS` to reuse an existing model directory. Your video stays on your machine.

Scrub the timeline and press **I** and **O** to set the range (up to 1,800 frames). Choose an output folder and **Export FBX**. This saves an animation-only FBX and an editable `.hmotion`; no target model is required. Import the FBX at scale 1 in ModelDoc. Drop the saved `.hmotion` into Mocap to trim or adjust stabilization without processing the video again. Zero disables cleanup.

To add the animation to a character, choose **Send to VMDL** and select a model inside your project's `Assets` folder. Toolgun backs up the model, adds the exported animation and checks it can read the sequence. Choose **Play on model** to preview it.

**Download / verify prepared weights** (`toolgun mocap weights`) optionally downloads precomputed tensors from [Toolgun's CDN](https://cdn.chomnr.com/toolgun/mocap/). The download is about 34 MB, or 1.3 GB with Radeon OpenCL. These files supplement the original models, not replace them. Without them, Toolgun computes the same transformations locally. Capture never downloads model weights.

Windows supports DirectML. Linux can use a discrete Radeon with OpenCL. On Linux x64 with a compatible NVIDIA driver, Mocap detects CUDA 12 and cuDNN 9 or offers **Download and enable CUDA** (`toolgun mocap cuda`). This optional 1.7 GB download installs NVIDIA libraries for your user only. **Not now** skips the download; capture still works on CPU. Allow extra disk space for GPU graphs. On Apple silicon, capture requires macOS 15 or later and uses Metal Performance Shaders for parts of the vision models, with CPU fallback.

```sh
./build.sh mocap
toolgun mocap install
toolgun mocap take.mp4 --start 0 --end 5 --smooth 0.8 --to walk.fbx
```

</details>

## License

Toolgun has no project-wide license yet. The motion capture worker is for noncommercial research and education. Model weights are not bundled. See the [third-party notices](mocap/Worker/THIRD_PARTY_NOTICES), [GVHMR terms](mocap/Inference/Gvhmr.LICENSE), and [SMPL-X license](https://smpl-x.is.tue.mpg.de/modellicense.html).
