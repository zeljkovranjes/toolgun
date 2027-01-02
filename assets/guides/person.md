# Making a new person for an s&box game

For an agent that is asked for a human character: an enemy, a shopkeeper, a player model. Read the `creature` guide first: how much to do, the order of work, the checks and how to try it are the same. Here is what is different with people.

## What is different

- **The skeleton is given.** Use the Human or Citizen skeleton, and clips, ragdoll, clothes and held items already fit. Do not invent bones.
- **Clips are mostly found, not made.** Stock clips first, then motion capture, then video, and by hand only what is left.
- **People see every mistake in people.** An animal that walks a little oddly is eerie; a man who does is broken.

## Order of work

1. **Body:** `toolgun rig FILE --profile human-male --to NEW.vmdl`, or `human-female` or `citizen`. Add `--match-height` when it has to share clips, and `--picture bones.png` to see the bones in the body. Look at the hands and shoulders with the arms out, down and in a crouch.
2. **Make only what is new.** If the body and clothes of a finished person will do, make only the head.
3. **Clips:**
   - `toolgun retarget stock --search WORD` finds s&box's own.
   - `toolgun retarget convert FILE --append MODEL` puts others on it.
   - What you animate yourself: `rig` with a second `--to rigged.glb`, animate that file, then `toolgun retarget append MODEL --clip rigged.glb:NAME --as NAME`.
   - `toolgun mocap VIDEO --to NEW.fbx` reads a video.
   - On a body of other proportions the feet may slide and the weight is no longer over them: `toolgun anim check`, then `toolgun anim weight --fix --replace`.
4. **Something to climb or hold on to:** `toolgun retarget fit MODEL --contact hands=rail@1.2` fits a clip to the height you have.
5. **Two people in one clip:** `toolgun retarget duo`, then `toolgun anim duo` to check where they touch, at the smallest and the largest size.
6. **Ragdoll and things held:** `toolgun ragdoll`, `toolgun hold`.
7. **Face:** `toolgun face transfer SOURCE TARGET`.
8. **All of it in one go:** `toolgun character FILE --clips FOLDER --to NEW.vmdl` does steps 1 and 3, the ragdoll of step 6, and step 7 when you add `--face HEAD`, and checks the result. Things held stay yours to do. When a step fails, mend what it names and run the same command again: it goes on from there. Use the single steps when something in it is wrong.

## Heads and faces

Stop for a look after the shape, after the texture and after the face shapes: each is costly to change later. Look from the front and the side, near and from across a room.

- **Keep the edge of the neck where it is,** and let all face shapes fade out above it, or a gap opens at the collar.
- **One sharpness everywhere.** Eyes or brows finer than the skin look pasted on.
- **Measure before you change sizes:** eyes that seem too small are mostly brows that are too high and too thin.
- **Shadow makes the eye:** all round it, grey-brown. The upper lid rests on the iris.
- **Not mirrored:** both halves a little different.
- **Mouth:** cut it open and hold the lips a few millimetres apart for the transfer, or both move together. It needs an inside.
- **Lids** need a piece of texture of their own, as dark as what is round them, or they glow in a blink.
- **Judge lids and shading in the engine,** not in the modelling program.

## Before it is done

- Seen at rest, walking, turning, hit, falling, limp and held by something.
- No errors when it loads.
- A likeness of a real person only with that person's leave.
