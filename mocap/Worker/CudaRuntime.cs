using System.IO.Compression;
using System.Runtime.InteropServices;
using Microsoft.ML.OnnxRuntime;

namespace HumanoidMocap.Worker;

internal static partial class CudaRuntime
{
#if !WINDOWS
    const string Driver = "libcuda.so.1";
#endif
    [DllImport(Driver)] static extern int cuInit(uint flags);
    [DllImport(Driver)] static extern int cuDriverGetVersion(out int version);
    [DllImport(Driver)] static extern int cuDeviceGetCount(out int count);
    [DllImport(Driver)] static extern int cuDeviceGet(out int device, int ordinal);
    [DllImport(Driver)] static extern int cuDeviceGetAttribute(out int value, int attribute, int device);
    [DllImport(Driver)] static extern int cuDeviceTotalMem_v2(out nuint bytes, int device);

    static readonly string Provider = Path.Combine(AppContext.BaseDirectory, "libonnxruntime_providers_cuda.so");
    static readonly string[] Libraries = ["libnvJitLink.so.12", "libnvrtc.so.12", "libcudart.so.12", "libcublasLt.so.12",
        "libcublas.so.12", "libcurand.so.10", "libcufft.so.11", "libcudnn.so.9"];
    static readonly int? Card = FindCard();
    static readonly string? Folder = Card is null ? null : RuntimeFolder();
    static volatile bool ready = Card is not null && Installed();

    static bool Installed()
    {
#if WINDOWS
        return Folder != null && File.Exists(Path.Combine(Folder, "lib", "onnxruntime_providers_cuda.dll"));
#else
        return TryInitialize();
#endif
    }

    internal static int? Adapter => ready ? Card : null;
    internal static bool NeedsInstall => !ready && Folder is not null;

    static int? FindCard()
    {
        if (RuntimeInformation.ProcessArchitecture != Architecture.X64 ||
            Environment.GetEnvironmentVariable("HUMANOID_MOCAP_DEVICE")?.ToLowerInvariant() is not (null or "auto" or "cuda" or "nvidia")) return null;
#if WINDOWS
        // CUDA ordinals are not DXGI indices. Never benchmark a different GPU.
        if (GpuBackbone.SelectedNvidiaLuid is not { } selected ||
            !File.Exists(Path.Combine(Environment.SystemDirectory, Driver))) return null;
#else
        if (!OperatingSystem.IsLinux() || !File.Exists(Provider)) return null;
#endif

        const int ComputeCapabilityMajor = 75, ComputeMode = 20, Prohibited = 2;
        try
        {
            if (cuInit(0) != 0 || cuDriverGetVersion(out var version) != 0 || version < 12000 ||
                cuDeviceGetCount(out var count) != 0) return null;
#if !WINDOWS
            bool forced = int.TryParse(Environment.GetEnvironmentVariable("HUMANOID_MOCAP_ADAPTER"), out var index);
#endif
            int? best = null;
            nuint largest = 0;
            for (int i = 0; i < count; i++)
            {
#if !WINDOWS
                if (forced && i != index) continue;
#endif
                if (cuDeviceGet(out var device, i) != 0) continue;
#if WINDOWS
                if (cuDeviceGetLuid(out var luid, out _, device) != 0 || luid != selected) continue;
#endif
                if (cuDeviceGetAttribute(out var major, ComputeCapabilityMajor, device) != 0 || major < 5 ||
                    cuDeviceGetAttribute(out var mode, ComputeMode, device) != 0 || mode == Prohibited ||
                    cuDeviceTotalMem_v2(out var bytes, device) != 0 || bytes < GpuBackbone.MinimumDedicatedBytes || bytes <= largest) continue;
                best = i;
                largest = bytes;
            }
            return best;
        }
        catch (Exception error) when (error is DllNotFoundException or EntryPointNotFoundException or BadImageFormatException)
        {
            return null;
        }
    }

    static string? RuntimeFolder()
    {
        var data = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData, Environment.SpecialFolderOption.DoNotVerify);
        return Path.IsPathFullyQualified(data) ? Path.Combine(data, "toolgun", "mocap", "cuda-12.8-cudnn-9.10-v1") : null;
    }

    // Preload in dependency order and keep the handles for the worker's lifetime. cuDNN and
    // NVRTC also open sibling libraries via $ORIGIN, so only load from the final directory.
    static bool TryInitialize()
    {
        var directory = Folder is null ? null : Path.Combine(Folder, "lib");
        if (directory != null && Directory.Exists(directory))
        {
            foreach (var name in Libraries)
                if (!NativeLibrary.TryLoad(Path.Combine(directory, name), out _)) return false;
        }
        else
        {
            // System installations may provide NVRTC and JIT linking transitively.
            foreach (var name in Libraries.AsSpan(2))
                if (!NativeLibrary.TryLoad(name, out _)) return false;
        }
        // ONNX Runtime owns the shared provider bridge. Loading the CUDA
        // provider .so directly skips that initialization and can crash.
        try
        {
            using var options = new SessionOptions();
            GpuBackbone.Configure(options, Card!.Value);
            return true;
        }
        catch (OnnxRuntimeException ex)
        {
            Console.Error.WriteLine($"CUDA unavailable: {ex.Message}");
            return false;
        }
    }

    internal static async Task Install(CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (Card is null)
            throw new InvalidOperationException("CUDA requires a supported NVIDIA GPU and a CUDA 12 capable driver on Linux or Windows x64.");
        if (Folder is null) throw new IOException("Cannot locate the user data folder for CUDA.");
#if WINDOWS
        Directory.CreateDirectory(Folder);
        if (ready && await WindowsAcceleration.Validate(token)) return;
#else
        if (ready) return;
        if (!OperatingSystem.IsLinux()) throw new PlatformNotSupportedException();
        Directory.CreateDirectory(Folder, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
#endif
        using var installLock = File.Open(Path.Combine(Folder, "install.lock"), FileMode.OpenOrCreate, FileAccess.Write, FileShare.None);
        var target = Path.Combine(Folder, "lib");
        var staging = Path.Combine(Folder, "unpacking");
        if (Directory.Exists(staging)) Directory.Delete(staging, true);
        Directory.CreateDirectory(staging);
#if WINDOWS
        var wheels = WindowsPackages();
#else
        var wheels = Packages();
#endif
        using var http = new HttpClient { Timeout = TimeSpan.FromHours(1) };
        try
        {
            long later = wheels.Where(w => !File.Exists(w.Path)).Sum(w => w.Bytes);
            foreach (var wheel in wheels)
            {
                token.ThrowIfCancellationRequested();
                if (!File.Exists(wheel.Path))
                {
                    later -= wheel.Bytes;
                    await ModelDownload.Fetch(http, wheel.Url, wheel.Path, wheel.Bytes, wheel.Sha256, Console.WriteLine, token, later);
                }
                else if (new FileInfo(wheel.Path).Length != wheel.Bytes || !await ModelDownload.Matches(wheel.Path, wheel.Sha256, token))
                {
                    File.Delete(wheel.Path);
                    throw new InvalidDataException($"Discarded {Path.GetFileName(wheel.Path)}: checksum mismatch. Retry the CUDA download.");
                }
                await Extract(wheel.Path, staging, token);
            }
            token.ThrowIfCancellationRequested();
            if (Directory.Exists(target)) Directory.Delete(target, true);
            Directory.Move(staging, target);
        }
        finally
        {
            if (Directory.Exists(staging)) Directory.Delete(staging, true);
        }

#if WINDOWS
        ready = await WindowsAcceleration.Validate(token);
        if (!ready) File.Delete(Path.Combine(target, "onnxruntime_providers_cuda.dll"));
#else
        ready = TryInitialize();
#endif
        if (!ready)
            throw new InvalidOperationException("ONNX Runtime could not initialize CUDA. Check your NVIDIA driver and system libraries.");
        foreach (var wheel in wheels)
        {
            File.Delete(wheel.Path);
            File.Delete(wheel.Path + ".sha256");
        }
    }

    static async Task Extract(string path, string staging, CancellationToken token)
    {
        var package = Path.GetFileName(path).Split('-')[0];
        Console.WriteLine($"Unpacking {package}…");
        using var archive = ZipFile.OpenRead(path);
        foreach (var entry in archive.Entries)
        {
            var name = entry.Name;
            if (name.StartsWith("license", StringComparison.OrdinalIgnoreCase)) name = package + "-" + name;
            else
            {
#if WINDOWS
                if (!name.EndsWith(".dll", StringComparison.OrdinalIgnoreCase) ||
                    !(entry.FullName.StartsWith("runtimes/win-x64/native/", StringComparison.Ordinal) ||
                      entry.FullName.StartsWith("nvidia/", StringComparison.Ordinal) && entry.FullName.Contains("/bin/", StringComparison.Ordinal))) continue;
#else
                if (!name.StartsWith("lib", StringComparison.Ordinal) || !name.Contains(".so.", StringComparison.Ordinal)) continue;
#endif
            }
            await using var input = entry.Open();
            await using var output = new FileStream(Path.Combine(staging, name), FileMode.CreateNew, FileAccess.Write, FileShare.None);
            await input.CopyToAsync(output, token);
        }
    }

    // NVIDIA's Linux x86-64 PyPI wheels. The download location and hashes never come from a model or a remote manifest.
    sealed record Wheel(string Url, long Bytes, string Sha256)
    {
        internal string Path { get; } = System.IO.Path.Combine(Folder!, System.IO.Path.GetFileName(Url));
    }

    static Wheel[] Packages() => [
        new("https://files.pythonhosted.org/packages/0d/9b/a997b638fcd068ad6e4d53b8551a7d30fe8b404d6f1804abf1df69838932/nvidia_cuda_runtime_cu12-12.8.90-py3-none-manylinux2014_x86_64.manylinux_2_17_x86_64.whl",
            954765, "adade8dcbd0edf427b7204d480d6066d33902cab2a4707dcfc48a2d0fd44ab90"),
        new("https://files.pythonhosted.org/packages/dc/61/e24b560ab2e2eaeb3c839129175fb330dfcfc29e5203196e5541a4c44682/nvidia_cublas_cu12-12.8.4.1-py3-none-manylinux_2_27_x86_64.whl",
            594346921, "8ac4e771d5a348c551b2a426eda6193c19aa630236b418086020df5ba9667142"),
        new("https://files.pythonhosted.org/packages/ba/51/e123d997aa098c61d029f76663dedbfb9bc8dcf8c60cbd6adbe42f76d049/nvidia_cudnn_cu12-9.10.2.21-py3-none-manylinux_2_27_x86_64.whl",
            706758467, "949452be657fa16687d0930933f032835951ef0892b37d2d53824d1a84dc97a8"),
        new("https://files.pythonhosted.org/packages/05/6b/32f747947df2da6994e999492ab306a903659555dddc0fbdeb9d71f75e52/nvidia_cuda_nvrtc_cu12-12.8.93-py3-none-manylinux2010_x86_64.manylinux_2_12_x86_64.whl",
            88040029, "a7756528852ef889772a84c6cd89d41dfa74667e24cca16bb31f8f061e3e9994"),
        new("https://files.pythonhosted.org/packages/1f/13/ee4e00f30e676b66ae65b4f08cb5bcbb8392c03f54f2d5413ea99a5d1c80/nvidia_cufft_cu12-11.3.3.83-py3-none-manylinux2014_x86_64.manylinux_2_17_x86_64.whl",
            193118695, "4d2dd21ec0b88cf61b62e6b43564355e5222e4a3fb394cac0db101f2dd0d4f74"),
        new("https://files.pythonhosted.org/packages/f6/74/86a07f1d0f42998ca31312f998bd3b9a7eff7f52378f4f270c8679c77fb9/nvidia_nvjitlink_cu12-12.8.93-py3-none-manylinux2010_x86_64.manylinux_2_12_x86_64.whl",
            39254836, "81ff63371a7ebd6e6451970684f916be2eab07321b73c9d244dc2b4da7f73b88"),
        new("https://files.pythonhosted.org/packages/fb/aa/6584b56dc84ebe9cf93226a5cde4d99080c8e90ab40f0c27bda7a0f29aa1/nvidia_curand_cu12-10.3.9.90-py3-none-manylinux_2_27_x86_64.whl",
            63619976, "b32331d4f4df5d6eefa0554c565b626c7216f87a06a4f56fab27c3b68a830ec9")
    ];
}
