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
| 3 Bones | `toolgun rig FILE --profile auto --to NEW.vmdl` (or quadruped, spider, insect, bird, dragon, snake, generic), or `existing` to keep the skeleton it has | Each limb bends where it should |
| 4 What stands and what holds | `toolgun anim check MODEL --save-contract`, then correct the feet and hands in `NAME.anim.json` | It lists every foot and hand, and nothing else |
| 5 Clips | `toolgun walk MODEL` for a first walk; then idle, attack, hurt and die; then what makes it special | The checks below pass |
| 6 Limp body | `toolgun body MODEL`: ragdoll, limbs that come off and the list of which limb is which | Thrown from a height it falls like a body; on a moving floor it stays lying |
| 7 Sounds | `toolgun anim events MODEL` finds the steps and blows; give it your sounds | Each is heard when it is seen |
| 8 Behaviour | From the game's own parts | It comes, attacks, is hurt and dies, and every state it can be in ends |
| 9 In the running game | With real keys and time running | See "Trying it" |
| 10 With a second player | Everything again, seen from the other machine | Both see the same |
| 11 Review | Somebody who did not build it reads the code and watches the films | What they found is mended |

Steps 2 to 7 and step 8 can run side by side once the clips have names. One owner for each file.

## Checking clips

Run these after every change to a clip, on the clips you changed:

1. `toolgun anim check MODEL`: trembling, feet that slide or float, limbs in each other or in the floor, loops and joins that do not meet. Faults have to go. Look at each warning once. What is meant goes into `NAME.anim.json`, not into your report.
2. `toolgun anim weight MODEL`: whether its feet could carry it, and whether it falls as a body does. `--fix` writes a mended copy; the original stays.
3. `toolgun anim film MODEL --to FOLDER`: each clip from the front and the side, at full and at quarter speed. **Look at the pictures.** The checks measure; they do not see that a walk is dull.

Write in `NAME.anim.json` which clip leads to which. Each clip begins and ends in the pose of the one it joins: a climb ends hanging, and the drop begins hanging.

To keep clips clean, change curves over the whole clip, never frame by frame: that is what trembles. Balance first, then part the limbs, then check both again, for the one undoes the other. Rebuild only what changed.

## Limp bodies

- Leave linear damping at 0. It is a drag against the world: with a high one a thrown body stops in the air, and a dead one is held back from a moving platform.
- Try it thrown, in a heap of ten, on a slope, on a moving floor and at a low frame rate.
- Dead ones that lie still should cost nothing: let them sleep.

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
