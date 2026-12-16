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

In **Retargeter → Mocap**, choose an MP4 or MOV showing one person. Install [FFmpeg](https://ffmpeg.org/download.html) 5.1 or newer on your `PATH`. **Download / verify models** downloads about 5.7 GB, checks SHA-256 hashes, and resumes interrupted downloads. Set `HUMANOID_MOCAP_MODELS` to reuse an existing model directory. Your video stays on your machine.

Capture up to 1,800 frames per take. Export to a new name, then choose **Open in Retargeter**. The FBX contains animation only. Import it at scale 1 in ModelDoc. Drop the saved `.hmotion` back into Mocap to adjust stabilization without processing the video again. Zero disables cleanup.

```sh
./build.sh mocap
toolgun mocap install
toolgun mocap take.mp4 --start 0 --end 5 --smooth 0.8 --to walk.fbx
```

</details>

## License

Toolgun has no project-wide license yet. The motion capture worker is for noncommercial research and education. Model weights are not bundled. See the [third-party notices](mocap/Worker/THIRD_PARTY_NOTICES), [GVHMR terms](mocap/Inference/Gvhmr.LICENSE), and [SMPL-X license](https://smpl-x.is.tue.mpg.de/modellicense.html).
