using System.Globalization;
using HumanoidMocap.Core.Motion;
using HumanoidMocap.Worker;

CultureInfo.CurrentCulture = CultureInfo.InvariantCulture;
using var stop = new CancellationTokenSource();
Console.CancelKeyPress += (_, e) => { e.Cancel = true; stop.Cancel(); };
try
{
    switch (args)
    {
        case ["install", var models]:
            Console.WriteLine("Installing body and finger models. See the GVHMR, SMPL-X and WiLoR research-use terms.");
            await BodyModelDownloads.Ensure(Path.GetFullPath(models), stop.Token);
            Console.WriteLine("Body and WiLoR finger models verified.");
            break;
        case ["ffmpeg"]:
            Console.WriteLine(await FfmpegRuntime.Ensure(stop.Token));
            break;
        case ["status"]:
            if (GpuBackbone.Device is { } device)
                Console.WriteLine($"Selected {device.Name} ({(OperatingSystem.IsWindows() ? "DirectML" : "CUDA")}).");
            else if (VisionModel.MetalEnabled) Console.WriteLine("Selected Apple Metal (MPS).");
            else if (RadeonVision.Enabled) Console.WriteLine("Selected Radeon OpenCL.");
            else Console.WriteLine("Selected CPU.");
            Console.WriteLine(FfmpegRuntime.Available ? "FFmpeg available." : "FFmpeg will be installed on first video use.");
#if MOCAP_CUDA
            if (CudaRuntime.NeedsInstall) Console.WriteLine("NVIDIA detected. Optional: toolgun mocap cuda (1.7 GB, requires consent).");
#endif
            break;
        case ["cuda-status"]:
#if MOCAP_CUDA
            Console.WriteLine(CudaRuntime.Adapter != null ? "ready" : CudaRuntime.NeedsInstall ? "install" : "unavailable");
#else
            Console.WriteLine("unavailable");
#endif
            break;
        case ["cuda"]:
#if MOCAP_CUDA
            await CudaRuntime.Install(stop.Token);
            Console.WriteLine("NVIDIA CUDA is ready for capture.");
            break;
#else
            throw new PlatformNotSupportedException("CUDA setup is only for Linux x64 with an NVIDIA GPU.");
#endif
        case ["weights", var destinationRoot]:
            await PreparedWeights.Install(Path.GetFullPath(destinationRoot), GpuBackbone.Device == null && RadeonVision.Enabled, stop.Token);
            break;
        case ["preview", var recording]:
            return CaptureClip.Preview(Path.GetFullPath(recording), stop.Token);
        case ["capture-frames", var directory, var source, var destination, var first, var after, var smoothing, var mode]:
            await Capture(Path.GetFullPath(directory), Path.GetFullPath(source), Path.GetFullPath(destination),
                0, 0, float.Parse(smoothing), mode, stop.Token, (int.Parse(first), int.Parse(after)));
            break;
        case ["capture", var folder, var file, var target, var from, var to, var amount, var camera]:
            await Capture(Path.GetFullPath(folder), Path.GetFullPath(file), Path.GetFullPath(target),
                double.Parse(from), double.Parse(to), float.Parse(amount), camera, stop.Token);
            break;
        default:
            throw new ArgumentException("Use toolgun mocap install, toolgun mocap weights or toolgun mocap INPUT --to NEW.fbx");
    }
    return 0;
}
catch (OperationCanceledException) when (stop.IsCancellationRequested) { return 130; }
catch (Exception error)
{
    Console.Error.WriteLine("toolgun-mocap: " + error.GetBaseException().Message);
    return 1;
}

static async Task Capture(string models, string input, string output, double start, double end,
    float smooth, string camera, CancellationToken token, (int First, int After)? selection = null)
{
    if (!File.Exists(input)) throw new FileNotFoundException($"Cannot find the recording: {input}");
    if (!output.EndsWith(".fbx", StringComparison.OrdinalIgnoreCase)) throw new ArgumentException("Choose an FBX output filename.");
    var cleaned = Path.ChangeExtension(output, ".hmotion");
    foreach (var path in new[] {output, cleaned})
        if (File.Exists(path) || Directory.Exists(path)) throw new IOException($"Already exists: {path}. Choose another output name.");
    if (!float.IsFinite(smooth) || smooth is < 0 or > 1) throw new ArgumentException("Smooth must be between 0 and 1.");
    if (!double.IsFinite(start + end) || start < 0 || (end != 0 && end <= start)) throw new ArgumentException("Invalid clip range.");
    if (camera is not ("auto" or "still" or "moving" or "raw")) throw new ArgumentException("Unknown camera mode.");

    string motion = input;
    if (input.EndsWith(".hmotion", StringComparison.OrdinalIgnoreCase))
    {
        if (start != 0 || end != 0 || camera != "auto") throw new ArgumentException("Range and camera options are only for video input.");
    }
    else
    {
        var metadata = PrefetchedFrames.Metadata(input);
        if (selection is { } range)
        {
            var times = metadata.CaptureTimes;
            CaptureClip.CheckRange(range, times.Length, CaptureClip.VideoLimit);
            start = times[range.First];
            end = range.After == times.Length ? metadata.Duration : times[range.After];
        }
        if (start >= metadata.Duration || end > metadata.Duration + 0.00001)
            throw new ArgumentException($"Clip range exceeds the recording ({metadata.Duration:0.###} seconds). Use End 0 for the remaining video.");
        if (end == 0) end = metadata.Duration;
        Console.WriteLine("Checking third-person models…");
        await BodyModelDownloads.CheckInstalled(models, token);
        var cache = Path.Combine(models, "captures");
        motion = BodyCapture.Run(new(input, models, cache, start, end, HorizontalFov: metadata.HorizontalFov), token, Console.WriteLine);
        Console.WriteLine($"Original reconstruction: {motion}");
        if (camera != "raw")
        {
            var tracked = File.Exists(Path.Combine(Path.GetDirectoryName(motion)!, BodyRefinement.CameraRotationFile));
            if (!tracked && camera == "moving") throw new InvalidDataException("Camera tracking was unavailable. Choose Raw to inspect the unrefined motion.");
            bool moving = camera == "moving" || (camera == "auto" && tracked);
            Console.WriteLine(moving ? "Following recorded camera rotation…" : "Refining contacts with a stationary camera…");
            motion = BodyRefinement.Run(new(motion, models, cache, !moving, moving), token, Console.WriteLine);
        }
    }
    token.ThrowIfCancellationRequested();
    var raw = MotionDocument.Parse(await File.ReadAllBytesAsync(motion, token));
    if (selection is { } trim && motion == input)
        CaptureClip.Trim(raw, trim);
    Console.WriteLine($"Cleaning {raw.Frames.Count} frames at {raw.SourceFps:0.##} fps…");
    var result = CaptureCleanup.Process(raw, smooth);
    var fbx = MotionFbxExport.WriteForModelDoc(result);
    Directory.CreateDirectory(Path.GetDirectoryName(output)!);
    var temp = output + "." + Guid.NewGuid().ToString("N");
    try
    {
        await File.WriteAllBytesAsync(temp, fbx, token);
        await File.WriteAllTextAsync(temp + ".hmotion", result.ToJson(), token);
        token.ThrowIfCancellationRequested();
        File.Move(temp + ".hmotion", cleaned);
        try { File.Move(temp, output); }
        catch (IOException) { File.Delete(cleaned); throw; }
    }
    finally
    {
        File.Delete(temp);
        File.Delete(temp + ".hmotion");
    }
    Console.WriteLine($"Saved {output} and {cleaned}");
}
