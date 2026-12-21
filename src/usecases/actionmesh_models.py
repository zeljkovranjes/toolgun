"""Download pinned ActionMeshV2 mesh dependencies using only Python 3."""
import hashlib
import json
import os
from pathlib import Path
import sys
import urllib.request


BLOCK = 4 * 1024 * 1024


def valid(path, size, sha256):
    if not path.is_file() or path.stat().st_size != size:
        return False
    digest = hashlib.sha256()
    with path.open('rb') as src:
        for block in iter(lambda: src.read(BLOCK), b''):
            digest.update(block)
    return digest.hexdigest() == sha256


def download(url, path, size, sha256):
    # A cancellation keeps the partial bytes, never a half-written model.
    # Include the pinned digest so another revision cannot resume this one.
    path.parent.mkdir(parents=True, exist_ok=True)
    part = path.with_name(path.name + '.' + sha256[:12] + '.part')
    if part.is_symlink():
        raise ValueError(f'Refusing to write through a link: {part}')
    offset = part.stat().st_size if part.exists() else 0
    if offset >= size:
        offset = 0
    request = urllib.request.Request(url, headers={'Range': f'bytes={offset}-'} if offset else {})
    with urllib.request.urlopen(request, timeout=120) as response:
        if response.status == 200:
            offset = 0
        elif response.status != 206 or response.getheader('Content-Range') != f'bytes {offset}-{size-1}/{size}':
            raise ValueError(f'Unexpected download range for {path.name}')
        with part.open('ab' if offset else 'wb') as out:
            done = offset
            while block := response.read(BLOCK):
                if done + len(block) > size:
                    raise ValueError(f'Download exceeds expected size: {path.name}')
                out.write(block)
                done += len(block)
                if done // (128 << 20) != (done - len(block)) // (128 << 20):
                    print(f'  {done / 1e6:.0f} / {size / 1e6:.0f} MB')
    if done != size:
        raise ValueError(f'Incomplete download of {path.name}. Run Download / verify again to resume.')
    if not valid(part, size, sha256):
        part.unlink()
        raise ValueError(f'SHA-256 mismatch for {path.name}; the download was discarded.')
    os.replace(part, path)


def install(root, manifest):
    for repo, info in manifest.items():
        for name, (size, sha256) in info['files'].items():
            path = root / repo / name
            print(f'Checking {repo}/{name}')
            if not valid(path, size, sha256):
                print(f'Downloading {repo}/{name} ({size / 1e6:.1f} MB)')
                download(f"https://huggingface.co/{repo}/resolve/{info['revision']}/{name}", path, size, sha256)
    print(f'Models verified: {root}')


def check_device(needs_mesh):
    try:
        import torch
    except ImportError:
        sys.exit('Choose the ActionMeshV2 Python environment with PyTorch installed, or use the hosted Space.')
    # PyTorch uses the cuda device API on both CUDA and HIP. Test kernels,
    # not just driver discovery, before downloading 20 GB on a new machine.
    if not torch.cuda.is_available():
        sys.exit('No GPU available to PyTorch. Choose a CUDA or ROCm environment, or use the hosted Space.')
    hip = torch.version.hip
    backend = f'ROCm {hip} (experimental)' if hip else f'CUDA {torch.version.cuda}'
    print(f'{backend}: {torch.cuda.get_device_name()}')
    dtype = torch.float16 if hip or torch.cuda.get_device_capability()[0] < 8 else torch.bfloat16
    q = torch.ones((1, 1, 16, 64), device='cuda', dtype=dtype)
    attention = torch.nn.functional.scaled_dot_product_attention(q, q, q)
    if not torch.allclose(attention, q):
        sys.exit('GPU attention check failed. Check the PyTorch build and GPU driver.')
    if needs_mesh:
        try:
            from diso import DiffDMC
            grid = torch.ones((8, 8, 8), device='cuda')
            grid[2:6, 2:6, 2:6] = -1
            vertices, faces = DiffDMC().to('cuda')(grid)
            if not faces.numel() or not torch.isfinite(vertices).all():
                raise RuntimeError('invalid surface')
        except (ImportError, OSError, AttributeError, RuntimeError) as exc:
            sys.exit(f'Video-only generation needs diso built for {backend}. Supply a posed GLB or OBJ instead, or use the hosted Space. ({exc})')


if __name__ == '__main__':
    if len(sys.argv) > 3:
        check_device(sys.argv[3] == '--video-only')
    install(Path(sys.argv[1]), json.loads(sys.argv[2]))
