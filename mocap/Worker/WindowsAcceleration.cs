#if WINDOWS
using System.ComponentModel;
using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using HumanoidMocap.Core;

namespace HumanoidMocap.Worker;

// The two NuGet providers ship different onnxruntime.dll builds. Never load them
// together. Keep the original worker available for DirectML if CUDA fails.
internal static class WindowsAcceleration
{
    internal sealed class ProviderFailure(Exception inner) : Exception("CUDA provider failed", inner);
    internal const int Failed = 75;
    const string Cuda = "CUDA", Direct = "DirectML";

    static string Profile
    {
        get
        {
            var driver = FileVersionInfo.GetVersionInfo(Path.Combine(Environment.SystemDirectory, "nvcuda.dll")).FileVersion;
            var id = $"{GpuBackbone.Device}:{driver}:{typeof(WindowsAcceleration).Module.ModuleVersionId}";
            return Path.Combine(CudaRuntime.DirectoryPath, Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(id))) + ".backend");
        }
    }

    internal static string? Choice
    {
        get
        {
            if (CudaRuntime.Adapter == null) return null;
            try { return File.Exists(Profile) ? File.ReadAllText(Profile) : null; }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
        }
    }

    static void Remember(string choice)
    {
        try { File.WriteAllText(Profile, choice); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            Console.Error.WriteLine($"Could not save the GPU benchmark: {e.Message}");
        }
    }

    static async Task<(int Code, string Output)> Run(string[] arguments, bool capture, CancellationToken token)
    {
        var start = new ProcessStartInfo(Environment.ProcessPath!)
        {
            UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true
        };
        foreach (var argument in arguments) start.ArgumentList.Add(argument);
        using var child = Process.Start(start) ?? throw new IOException("Could not start the GPU worker.");
        using var limit = CancellationTokenSource.CreateLinkedTokenSource(token);
        if (!capture) limit.CancelAfter(TimeSpan.FromMinutes(5));
        using var registration = limit.Token.Register(() =>
        {
            try { if (!child.HasExited) child.Kill(entireProcessTree: true); }
            catch (InvalidOperationException) { } // Process exited between the check and Kill.
        });
        var errors = child.StandardError.ReadToEndAsync();
        var output = new StringBuilder();
        while (await child.StandardOutput.ReadLineAsync() is { } line)
        {
            if (capture) Console.WriteLine(line);
            else if (line.StartsWith("benchmark:", StringComparison.Ordinal)) output.Append(line[10..]);
        }
        await child.WaitForExitAsync();
        token.ThrowIfCancellationRequested();
        var error = await errors;
        if (child.ExitCode != 0 && capture && child.ExitCode == 1) Console.Error.Write(error);
        return (child.ExitCode, output.ToString());
    }

    internal static async Task<bool> Validate(CancellationToken token) =>
        (await Run(["--cuda-worker", "validate"], false, token)).Code == 0;

    static async Task<bool> Benchmark(string models, CancellationToken token)
    {
        Console.WriteLine("Comparing DirectML and CUDA on this GPU (one-time setup)…");
        var baseline = await Run(["benchmark-vision", models], false, token);
        if (baseline.Code != 0) return false;
        var candidate = await Run(["--cuda-worker", "benchmark-vision", models], false, token);
        if (candidate.Code != 0) return false;
        var dml = JsonSerializer.Deserialize<ProviderSample[]>(baseline.Output)!;
        var cuda = JsonSerializer.Deserialize<ProviderSample[]>(candidate.Output)!;
        for (int i = 0; i < 2; i++)
            Console.WriteLine($"{(i == 0 ? "ViTPose" : "HMR2")} · DirectML {dml[i].Milliseconds:F2} ms · CUDA {cuda[i].Milliseconds:F2} ms");
        return cuda[0].PreferOver(dml[0]) && cuda[1].PreferOver(dml[1]);
    }

    // Null lets the caller proceed with its original DirectML path.
    internal static async Task<int?> TryCapture(string[] args, CancellationToken token)
    {
        if (CudaRuntime.Adapter == null || args[2].EndsWith(".hmotion", StringComparison.OrdinalIgnoreCase)) return null;
        try
        {
            var choice = Choice;
            if (choice is not (Cuda or Direct))
            {
                if (!File.Exists(Path.Combine(args[1], "vitpose/vitpose-h-multi-coco.pth")) ||
                    !File.Exists(Path.Combine(args[1], "hmr2/hmr2.ckpt"))) return null;
                choice = await Benchmark(args[1], token) ? Cuda : Direct;
                Remember(choice);
            }
            Console.WriteLine($"Using {choice} for capture.");
            if (choice != Cuda) return null;
            var result = await Run(["--cuda-worker", .. args], true, token);
            // Input, cancellation and export errors are not GPU failures.
            if (result.Code is 0 or 1 or 130) return result.Code;
            Remember(Direct);
            Console.WriteLine("CUDA stopped working. Retrying with DirectML.");
        }
        catch (Exception e) when (e is IOException or Win32Exception or JsonException or UnauthorizedAccessException)
        {
            Console.WriteLine($"Using DirectML: {e.Message}");
        }
        return null;
    }
}
#endif
