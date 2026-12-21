"""Save an optional editable scene. Generation and FBX never invoke Blender."""
import json
import struct
import sys

import bpy

source, destination = sys.argv[sys.argv.index('--') + 1:]
with open(source, 'rb') as stream:
    stream.seek(12)
    length, kind = struct.unpack('<I4s', stream.read(8))
    doc = json.loads(stream.read(length))

# ActionMeshV2 uses the same dense timeline for every deformation channel.
# Set the rate before import: Blender converts seconds into frame positions.
sampler = doc['animations'][0]['samplers'][0]
times = doc['accessors'][sampler['input']]
span = times['max'][0] - times['min'][0]
fps = (times['count'] - 1) / span if span > 0 else 24
bpy.ops.wm.read_factory_settings(use_empty=True)
scene = bpy.context.scene
scene.render.fps = max(1, round(fps))
scene.render.fps_base = scene.render.fps / fps
if 'FINISHED' not in bpy.ops.import_scene.gltf(filepath=source) or not bpy.data.actions:
    raise ValueError('Blender could not import the GLB animation.')
scene.frame_start = min(round(a.frame_range[0]) for a in bpy.data.actions)
scene.frame_end = max(round(a.frame_range[1]) for a in bpy.data.actions)
scene.frame_set(scene.frame_start)
bpy.ops.file.pack_all()
bpy.ops.wm.save_as_mainfile(filepath=destination)
