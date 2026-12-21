"""Opt-in client for Meta's public ActionMeshV2 Space. No account/token required."""
import os
import shutil
import sys
from pathlib import Path
from tempfile import TemporaryDirectory

os.environ['GRADIO_ANALYTICS_ENABLED'] = 'False'
try:
    from gradio_client import Client, handle_file
except ImportError:
    sys.exit('Install gradio_client in the selected Python environment: python -m pip install -U gradio_client')


def generate(video, asset, output, seed, fmt, frames, stride):
    # Gradio keeps the selected mode and files in the same session. Never
    # submit an example if the upload or the selection step failed.
    with TemporaryDirectory(dir=output) as tmp:
        client = Client('https://facebook-actionmeshv2.hf.space/', download_files=tmp, verbose=False)
        mode = 'video_3d' if asset else 'video'
        settings = (int(frames) or 301, int(stride)) * 2
        client.predict(mode, api_name='/on_mode')
        print('Uploading selected files to facebook/ActionMeshV2…')
        files = (handle_file(video), None, handle_file(asset)) if asset else (None, handle_file(video), None)
        selection = client.predict(*files, *settings, api_name='/on_own_files')
        if selection[0] != mode:
            sys.exit('The ActionMeshV2 Space did not accept the requested input mode.')
        print('Waiting for the hosted GPU and generating motion…')
        result = client.predict(int(seed), fmt, *settings, api_name='/on_animate')
        if not isinstance(result[0], str):
            sys.exit(str(result[2]) or 'The Space did not return an animated GLB.')
        glb = Path(result[0]).resolve(strict=True)
        if not glb.is_relative_to(Path(tmp).resolve()) or glb.suffix.lower() != '.glb':
            sys.exit('Unexpected file returned by the ActionMeshV2 Space.')
        shutil.move(glb, Path(output) / 'animated.glb')
        print(result[2])


generate(*sys.argv[1:])
