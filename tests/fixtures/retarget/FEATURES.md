# humanoid-retargeter features for toolgun's retargeter

From humanoid-retargeter's README, CHANGELOG and docs. Each item names the step it lands in
(0 = bone mapping, 1-6 = the spec's steps, X = export/VMDL work beside the steps).

- [x] 0: Read FBX 7.x (binary, ASCII), glTF, GLB, BVH, VMDL (prefabs, AnimationList, AnimGraph2 .ag/.skel/.anim) and Source MDL skeletons
- [ ] 0: Read DMX meshes and clips (Citizen's head and face clips are DMX)
- [ ] 0: Read MMD VMD/VPD/PMX, RenderWare ANM/DFF, Ant/CBA (humanoid-retargeter's other readers)
- [x] 0: Textured mesh preview data: FBX/glTF materials, VMDL .vmat colour textures
- [x] 0: Built-in presets (Mixamo, ActorCore, UE Mannequin, Biped, Rigify, VRM, SMPL, Valve Biped, s&box, ...)
- [x] 0: Auto-map unknown rigs from names and structure, with confidence; save as a user preset
- [ ] 0: Manual mapping correction in the window (GUI)
- [x] 0: Body profiles, rig kind and source/target compatibility verdict
- [ ] 1: Retarget role by role from rest-relative deltas, spine spread, twist bones regenerated
- [ ] 1: "Natural shoulders, neck, head, feet": keep the target's own carriage (rest-relative delta) or impose the source's (absolute direction) - the proportion option
- [ ] 1: Hip scale (horizontal/vertical, auto from hip height); root motion keep / strip (in place) / extract
- [ ] 1: Sample fps; looping from source or forced on/off
- [ ] 1: Finger transfer
- [ ] 2: Foot-plant cleanup (no sliding); footstep events (AE_FOOTSTEP) from detected plants
- [ ] 2: Arm effector IK (wrists onto limb-length-normalized source hand positions)
- [ ] 3: Self-contact / penetration sphere solver
- [ ] 4: Ground and sliding contact terms, repulsion/attraction terms
- [ ] 5: Penetration post-pass
- [ ] 6: Patch matching for non-humanoid or very different rigs (dog, horse, ...)
- [ ] X: Trim per clip: keep or delete a frame range, undo/redo, restore; travel continues across cuts
- [ ] X: Mirrored variants (_M) and additive variants (<clip>_delta against a frame)
- [ ] X: Output a new animation VMDL with DMX clips
- [ ] X: Splice clips into an existing VMDL: backup first, replace same-named AnimFiles only, refuse name collisions with other nodes, never overwrite anything else
- [ ] X: Replace existing (stock) animations with chosen retargeted ones, on AnimGraph1 sequences and AnimGraph2 clip/pose nodes (graph keeps a .bak)
- [ ] X: Create Citizen animation models: AnimGraph2 graph copied/rebased onto the model's skeleton, stock clips retargeted, AnimGraph1 graph beside it
- [ ] X: Bake the s&box IK helper bones (foot/hand IK targets, root_IK) the way stock Citizen clips drive them, so the default animgraph works
- [ ] X: 2D view (side/front/back/3-4 camera), 2D sprite targets and frames (humanoid-retargeter extra; not in the spec)
