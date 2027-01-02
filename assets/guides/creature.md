# Making a new creature for an s&box game

For an agent that is asked for a monster, an animal, a robot or any other body that is not a person. It gives the order of work, what each step has to reach before the next begins, and the mistakes that cost the most. For a person read the `person` guide after this one.

## How much of this to use

- **Only a new skin, a sound or a fix:** do that and nothing else. Check what you changed.
- **A new creature on a skeleton that exists:** start at step 2. Hours.
- **A new kind of body:** everything below. Days.

Do not ask what you were already told, and do not ask twice. Ask in one go for what is missing of these five:

1. What it is, how large, pictures of it.
2. How it arrives and how it leaves.
3. How it attacks, and what a player can do about it.
4. How much it takes, what comes off, and whether the dead stay lying.
5. How it looks and sounds.

Anything that changes bones or clips has to be known before the rig: it grabs somebody, it climbs, it loses limbs, it is carried. Answer the rest yourself and write the answers down: its speed against the player's, the doors it must fit through, how many there are at once, what it does when it can reach nobody.

Set a limit of time before you start. At the limit, show what there is.

## Order of work

| Step | Do | Done when |
| --- | --- | --- |
| 1 Rough one in play | A grey shape with bones, a walk and one attack | The user has seen it in the game and said yes, no or "also this" |
| 2 Mesh | One mesh, few materials, its origin on the floor under it | No corner without a bone, nothing overlaps in the texture layout |
| 3 Bones | `toolgun rig FILE --profile bird --to NEW.vmdl --picture bones.png`, with what it is: quadruped, bird, dragon, spider, insect, snake, winged-humanoid. `auto` only if you do not know; `existing` to keep the skeleton it has. See "Bones" | In the picture the head bone is in the head, and each limb bends where it should |
| 4 What stands and what holds | `toolgun anim check MODEL --save-contract`, then correct the feet, hands and weight in `NAME.anim.json` | It lists every foot and hand, and nothing else |
| 5 Clips | `toolgun walk MODEL` for a first walk; then idle, attack, hurt and die; then what makes it special. See "Your own clips" | The checks below pass |
| 6 Limp body | `toolgun body MODEL --picture bodies.png`: ragdoll, limbs that come off and the list of which limb is which. See "Limp bodies" | Thrown from a height it falls like a body; on a moving floor it stays lying |
| 7 Sounds | `toolgun anim events MODEL` finds the steps and blows; give it your sounds. See "Sounds" | Each is heard when it is seen |
| 8 Behaviour | From the game's own parts | It comes, attacks, is hurt and dies, and every state it can be in ends |
| 9 In the running game | With real keys and time running | See "Trying it" |
| 10 With a second player | Everything again, seen from the other machine | Both see the same |
| 11 Review | Somebody who did not build it reads the code and watches the films | What they found is mended |

Steps 2 to 7 and step 8 can run side by side once the clips have names. One owner for each file.

## Bones

- **Name it if you know it.** `bird` is right for all that walk on two legs with a level body, an ostrich or a dinosaur too.
- **Look at the picture before you go on.** Rigged the wrong way round, with the head in its tail, a creature passes every later check. `rig` says which end it takes for the head, and how to say that it is the other: `--facing`.
- **A joint is missing:** `--add-bone thigh_L/foot_L=shin_L` puts one halfway between two, `--add-bone head=jaw` one at an end, and `--point NAME=X,Y,Z` moves any of them.
- **Much is wrong:** `--save-template FILE.json`, correct the file, then `--template FILE.json`. `toolgun rig --help` says what is in it.

## Your own clips

1. Take the bones out: the `rig` command of step 3 with a second `--to rigged.glb`. Animate that file in Blender or with a script; one file can hold all clips. Do not rename bones or move them at rest.
2. `toolgun retarget append MODEL --clip clips.glb:peck --as peck` puts one in. `--loop on` or `--loop off` says whether it goes round; without it the contract decides, or else how the clip moves.
3. After the first walk, fill in `NAME.anim.json`: which clips loop, and which leads to which: `"clips": {"peck": {"loops": false, "starts": "idle", "ends": "idle"}}`. `anim check` then holds each clip to it.
4. A better version takes the place of the old one: `--replace peck` instead of `--as peck`.

## Checking clips

Run these after every change to a clip, on the clips you changed:

1. `toolgun anim check MODEL`: trembling, feet that slide or float, limbs in each other or in the floor, loops and joins that do not meet. Faults have to go. Look at each warning once. What is meant goes into `NAME.anim.json`, not into your report.
2. `toolgun anim weight MODEL`: whether its feet could carry it, and whether it falls as a body does. `--fix --to FILE` writes a mended copy, `--fix --replace` puts it in the place of the old one.
3. `toolgun anim film MODEL --to FOLDER --only sheet`: twelve stills of each clip from the front and the side, in seconds. **Look at the pictures.** The checks measure; they do not see that a walk is dull. Make videos (`--only mp4`) at the end, when the stills are right: they take far longer.

Each clip begins and ends in the pose of the one it joins: a climb ends hanging, and the drop begins hanging.

To keep clips clean, change curves over the whole clip, never frame by frame: that is what trembles. Balance first, then part the limbs, then check both again, for the one undoes the other. Rebuild only what changed.

**Balance in numbers.** To move its weight, a body pushes against the ground, and the push has to stay under its feet. For a body whose weight is 1 m up, the push goes this far past it; twice as high, twice as far:

| The weight moves | in | the push goes |
| --- | --- | --- |
| 5 cm | 0.5 s | 12 cm |
| 10 cm | 1 s | 6 cm |
| 20 cm | 0.5 s | 49 cm |

Where that is more than its feet are long, slow the move down (half as fast needs a quarter), let the hips go back as the head goes forward, or take a step. A body that is pushed or falls is not meant to balance: put `"ignore": ["balance"]` at that clip in `NAME.anim.json`.

## Limp bodies

- **Give its weight:** `--mass KG`, or for good `"weight_kg"` in `NAME.anim.json`. Without it the weight is a guess from its size, and `--save-contract` writes that guess into the contract: correct it there.
- **Look at the bodies** in `bodies.png`: every joint that is to hang needs one. A long neck gets one for each bone.
- **Look at the pieces:** `toolgun gibs MODEL --dry-run --picture pieces.png` shows them pulled apart.
- The prefab it makes lies limp after an ordinary death and breaks apart only at an explosion or a very hard hit. That is `Break` on its Gibs component.
- Leave linear damping at 0. It is a drag against the world: with a high one a thrown body stops in the air, and a dead one is held back from a moving platform.
- Try it thrown, in a heap of ten, on a slope, on a moving floor and at a low frame rate.
- Dead ones that lie still should cost nothing: let them sleep.

## Sounds

- A `.sound` file is what the game plays: a small JSON file that names one or more recordings, how loud they are and how far they carry. Give `toolgun anim events` a `.wav` of your project and it writes one beside it. To write one yourself, copy one from the install, such as `addons/content/Assets/sounds/sbox/doors/door-open-wood.sound`, and change `Sounds`: `Assets/sounds/bird/step.wav` is `sounds/bird/step.vsnd` there.
- `toolgun anim events MODEL --sound step=PATH,land=PATH,hit=PATH --write` puts a sound at each step, landing and blow it found.
- What it cannot know, such as a cry, goes in by hand: `--add hurt:0.1=PATH`, with the clip and the second.

## Walking

`toolgun walk` makes the walk in two ways, from the same settings:

- `--as clip`: a clip like any other. For flat ground, many at once, or a walk somebody will work on.
- `--as live`: a component that places each foot on the ground as it goes. For slopes, stairs, moving floors, and bodies with many legs.

## Trying it

- **Only what was seen in play with time running counts.** A still hides sliding feet.
- **Press each control once with a real key.** A script that calls the method behind it hides what is in the way.
- **A check that ran nothing has not passed.** Read the exit code and how many clips it looked at.
- Try what goes wrong: it dies while it holds somebody; the one it holds leaves the game; a limb is off; two go for the same player; a doorway; a wall between; nobody in reach; the level ends in the middle of it.
- **Fair:** each strong move has a warning, a way out in time, and something a friend can do.

## What to tell the user

Short films early and often. Say what you measured, what you guessed and what you did not try. Look up the licence of every model, sound and motion before it goes into a game that is sold: some motion models are for research only, and Toolgun prints the licence of those it uses.
