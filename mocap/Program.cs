using System.Globalization;
using HumanoidMocap.Core.Motion;
using HumanoidMocap.Worker;

CultureInfo.CurrentCulture = CultureInfo.InvariantCulture;
using var stop = new CancellationTokenSource();
Console.CancelKeyPress += (_, e) => { e.Cancel = true; stop.Cancel(); };
try
{
#if WINDOWS
    if (args is ["--cuda-worker", ..])
    {
        try { CudaRuntime.EnableWindows(); }
        catch (Exception e) when (e is InvalidOperationException or DllNotFoundException or BadImageFormatException
            or EntryPointNotFoundException or TypeInitializationException or Microsoft.ML.OnnxRuntime.OnnxRuntimeException)
        {
            throw new WindowsAcceleration.ProviderFailure(e);
        }
        args = args[1..];
        if (args is ["validate"]) return 0;
    }
    else if (args is ["capture" or "capture-frames", _, _, _, _, _, _, _] &&
        await WindowsAcceleration.TryCapture(args, stop.Token) is { } exitCode) return exitCode;
#endif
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
        case ["benchmark-vision", var modelDir]:
            Console.WriteLine("benchmark:" + System.Text.Json.JsonSerializer.Serialize(VisionBenchmark.Measure(modelDir, stop.Token)));
            break;
        case ["status"]:
#if WINDOWS
            var provider = WindowsAcceleration.Choice ?? (CudaRuntime.Adapter == null ? "DirectML" : "DirectML / CUDA benchmark pending");
#else
            const string provider = "CUDA";
#endif
            if (GpuBackbone.Device is { } device)
                Console.WriteLine($"Selected {device.Name} ({provider}).");
            else if (VisionModel.MetalEnabled) Console.WriteLine("Selected Apple Metal (MPS).");
            else if (RadeonVision.Enabled) Console.WriteLine("Selected Radeon OpenCL.");
            else Console.WriteLine("Selected CPU.");
            Console.WriteLine(FfmpegRuntime.Available ? "FFmpeg available." : "FFmpeg will be installed on first video use.");
#if WINDOWS
            if (CudaRuntime.NeedsInstall) Console.WriteLine("NVIDIA detected. Optional: toolgun mocap cuda (2.03 GB, requires consent).");
#elif MOCAP_CUDA
            if (CudaRuntime.NeedsInstall) Console.WriteLine("NVIDIA detected. Optional: toolgun mocap cuda (1.7 GB, requires consent).");
#endif
            break;
        case ["cuda-status"]:
#if MOCAP_CUDA || WINDOWS
            Console.WriteLine(CudaRuntime.Adapter != null ? "ready" : CudaRuntime.NeedsInstall ? "install" : "unavailable");
#else
            Console.WriteLine("unavailable");
#endif
            break;
        case ["cuda"]:
#if MOCAP_CUDA || WINDOWS
            await CudaRuntime.Install(stop.Token);
            Console.WriteLine(OperatingSystem.IsWindows() ? "CUDA installed. Toolgun compares it with DirectML on first capture." : "NVIDIA CUDA is ready for capture.");
            break;
#else
            throw new PlatformNotSupportedException("CUDA setup is only for Linux or Windows x64 with an NVIDIA GPU.");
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
#if WINDOWS
    if (error is WindowsAcceleration.ProviderFailure) return WindowsAcceleration.Failed;
#endif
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
        if (end - start > 60)
            Console.WriteLine($"Long clip: {TimeSpan.FromSeconds(end - start):m\\:ss} minutes. It takes more time, memory and disk space.");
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
        result.Write(temp + ".hmotion");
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
