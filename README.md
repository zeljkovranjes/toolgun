toolgun
=======

<img src="assets/toolgun.svg" alt="toolgun" width="96" align="right">

[<img alt="github" src="https://img.shields.io/badge/github-zeljkovranjes/toolgun-8da0cb?style=for-the-badge&labelColor=555555&logo=github" height="20">](https://github.com/zeljkovranjes/toolgun)
[<img alt="docs" src="https://img.shields.io/badge/docs-wiki-66c2a5?style=for-the-badge&labelColor=555555" height="20">](https://github.com/zeljkovranjes/toolgun/wiki)

toolgun is an s&box toolkit, written in [Odin], that retargets animations onto
s&box characters, rigs unrigged humanoid meshes, retargets first-person arm and
weapon animations, and installs and repairs s&box, from the command line or a
window.

[Odin]: https://odin-lang.org

```console
$ ./build.sh
$ build/toolgun project check ~/MyGame
$ build/toolgun-gui
```

`build.sh` needs the Odin compiler on the `PATH` and writes `build/toolgun`
and `build/toolgun-gui`; `./build.sh cli` builds only the command line tool.
The window needs SDL3, and a C compiler (`cc`) to build Odin's stb_truetype
into `build/odin` (your Odin install is left as it is).
With the .NET 10 SDK (on the `PATH` or in `~/.dotnet`) it also builds the
editor hook, `build/toolgun-hook.dll`.

<br>

## Features

- **Retargeter:** retargets humanoid animations from FBX, glTF, BVH or DMX onto the s&box Citizen, Human or your own armature, with planted feet and a quality report per clip.
- **Smart Port:** gives your character another model's whole animation setup (clips, graph, attachments and IK), read straight from its compiled files.
- **Rigger:** rigs and skins an unrigged humanoid mesh as a Citizen, Human Citizen Male or Human Citizen Female, checked in stress poses.
- **Arm Retargeter:** retargets first-person hand, arm and weapon animations onto your FPS arms, with the hands held on the weapon's grip.
- **Setup and repair:** `toolgun setup` installs s&box on Linux, macOS and Windows, and `toolgun doctor --fix` repairs an install that won't run.
- **The editor on a Mac:** runs s&box's editor on a Mac through Wine, at 60 fps on an M1.

The [wiki] covers each one with examples.

[wiki]: https://github.com/zeljkovranjes/toolgun/wiki

<br>

## Example

```console
$ toolgun project new "My Cool Game" --template game.playercontroller
/home/me/my_cool_game/my_cool_game.sbproj
toolgun: created My Cool Game from the game.playercontroller template

$ toolgun project check addons/chomnrs-playground
/mnt/projects/sbox/addons/chomnrs-playground/chomnrs_playground.sbproj
  error  ParentPackage "facepunch.sandbox#local" is not a package ident such as facepunch.sandbox, so the addon is not compiled against its parent
1 error, 0 warnings
```

`project check` exits with 1 when a project has an error, so it can gate a
commit or a CI job.

<br>

## Comparison to sbox-cli

`sbox-cli`, which ships with s&box, needs a running editor or game. toolgun
doesn't: it works on project files and the install directly.

<br>

#### License

<sup>
toolgun has no license file yet.
</sup>
