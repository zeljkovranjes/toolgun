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

- **Characters:** Rigger, Face shapes, Ragdoll and hitboxes, Sway for tails, hair and skirts.
  In **Rigger → Test**, choose **Pick on model** or select a mesh or material from the list. Drag the cross in the original pose to move that part. Use **Attach to head** or pick another bone for a rigid accessory. **Restore** removes that part’s edits. **Save fixes** remembers corrections locally for the same model; **Save rig** exports them without changing the source file.
- **Animation:** Retargeter, Arm Retargeter, Smart Port, Stock Animations, Clip Editor and Duo.
- **Mocap:** capture body and finger motion from video, export FBX or send directly to a VMDL.
- **Importers:** Unity, Unreal, Godot and Weapon Importer.
- **Assets:** LODs and collision, Material converter, Shader quality and Asset check.
- **Publish:** put a model on sbox.game without opening the editor.
- **Projects:** create and launch projects, switch branches, update the editor and fix setup issues with Doctor.
- **Automation:** command line and s&box editor MCP tools.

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
```

`project check` exits with code 1 if it finds a project error. Run `toolgun --help` for all commands.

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

Toolgun has no project-wide license yet. The motion capture worker is for noncommercial research and education. Model weights are not bundled. See the [third-party notices](mocap/Worker/THIRD_PARTY_NOTICES), [GVHMR terms](mocap/Inference/Gvhmr.LICENSE), and [SMPL-X license](https://smpl-x.is.tue.mpg.de/modellicense.html).
