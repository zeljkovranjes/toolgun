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

[Download Toolgun](https://github.com/zeljkovranjes/toolgun/releases/latest), extract the archive and run `toolgun-gui`.

Drop a project folder or `.sbproj` onto the launcher, or open a tool directly:

- **Rigger** — add a skeleton and skin weights to a character.
- **Retargeter → Smart Port** — transfer animations to another character.
- **Retargeter → Mocap** — turn a video into an animation.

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
2. On first use, click **Download / verify models** (5.7 GB). Toolgun installs FFmpeg if needed.
3. Press **I** to mark the start and **O** to mark the end.
4. Choose an output folder and click **Export FBX**. Keep the `.hmotion` file to edit the clip later.

To preview it on a character, click **Send to VMDL**, choose a model in your project's `Assets` folder, then click **Play on model**.

Your video stays on your computer. Mac capture requires Apple silicon and macOS 15 or later.

</details>

## License

Toolgun has no project-wide license yet. The motion capture worker is for noncommercial research and education. Model weights are not bundled. See the [third-party notices](mocap/Worker/THIRD_PARTY_NOTICES), [GVHMR terms](mocap/Inference/Gvhmr.LICENSE), and [SMPL-X license](https://smpl-x.is.tue.mpg.de/modellicense.html).
