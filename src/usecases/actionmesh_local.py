"""Drive the official mesh pipeline with the checkout's own CLI and defaults."""
import os
os.environ.setdefault('PYTORCH_CUDA_ALLOC_CONF', 'expandable_segments:True')

import torch
from inference import video_to_4d as video

args = video._parser().parse_args()
video._check_files(args)
frames = video.load_frames(args.input, args.start_frame, args.stride, args.max_frames)
minimum = video.ActionMeshV2Config.window_size
if len(frames) < minimum:
    raise ValueError(f'Need at least {minimum} frames after trimming and stride, got {len(frames)}.')
frames = video.preprocess_frames(frames, video.BackgroundRemover(args.device, args.rmbg, args.local_dir))

# Turing can emulate bfloat16 but lacks native BF16 attention kernels. The
# math fallback materializes the full attention matrix even in low VRAM mode.
config = {}
if torch.version.hip or torch.cuda.get_device_capability()[0] < 8:
    config['dtype'] = torch.float16
    config['motion_dtype'] = torch.float16
    config['tf32'] = False
    print('Using FP16 attention on ROCm or pre-Ampere CUDA hardware.')

pipeline = video.ActionMeshV2.from_pretrained(
    args.weights, representation='mesh', dinov2=args.dinov2, triposg=args.triposg,
    device=args.device, verbose=True, seed=args.seed, low_vram=args.low_vram, **config,
)
pipeline.load_models(generate=args.asset is None)
result = pipeline.animate(frames, args.asset)
rate = args.fps or (video.video_fps(args.input) or video.DEFAULT_FPS) / args.stride
result.save(args.output, fps=rate, save_frames=args.save_frames, glb_format=args.glb_format)
print(f'Generated {len(frames)} frames at {rate:g} fps.')
