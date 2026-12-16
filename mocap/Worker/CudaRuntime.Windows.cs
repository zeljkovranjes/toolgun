#if WINDOWS
using System.Runtime.InteropServices;
using Microsoft.ML.OnnxRuntime;

namespace HumanoidMocap.Worker;

internal static partial class CudaRuntime
{
    const string Driver = "nvcuda.dll";
    [DllImport(Driver)] static extern int cuDeviceGetLuid(out ulong luid, out uint node, int device);
    [DllImport("kernel32.dll")] static extern bool SetDefaultDllDirectories(uint flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)] static extern IntPtr AddDllDirectory(string directory);

    internal static bool Active { get; private set; }
    internal static string DirectoryPath => Folder!;

    // DirectML and CUDA use different builds of onnxruntime.dll. Only the isolated
    // CUDA worker changes its DLL search path, before creating any ONNX sessions.
    internal static void EnableWindows()
    {
        if (Adapter is not { } index) throw new InvalidOperationException("The optional Windows CUDA runtime is not available.");
        var lib = Path.Combine(DirectoryPath, "lib");
        if (!SetDefaultDllDirectories(0x1000) || AddDllDirectory(lib) == IntPtr.Zero)
            throw new InvalidOperationException("Could not enable the Windows CUDA library folder.");
        var runtime = NativeLibrary.Load(Path.Combine(lib, "onnxruntime.dll"));
        OrtEnv.DisableDllImportResolver = true;
        NativeLibrary.SetDllImportResolver(typeof(OrtEnv).Assembly,
            (name, _, _) => name == "onnxruntime" ? runtime : IntPtr.Zero);
        Active = true;
        using var options = new SessionOptions();
        GpuBackbone.Configure(options, index);
    }

    static Wheel[] WindowsPackages() => [
        new("https://files.pythonhosted.org/packages/30/a5/a515b7600ad361ea14bfa13fb4d6687abf500adc270f19e89849c0590492/nvidia_cuda_runtime_cu12-12.8.90-py3-none-win_amd64.whl",
            944318, "c0c6027f01505bfed6c3b21ec546f69c687689aad5f1a377554bc6ca4aa993a8"),
        new("https://files.pythonhosted.org/packages/70/61/7d7b3c70186fb651d0fbd35b01dbfc8e755f69fd58f817f3d0f642df20c3/nvidia_cublas_cu12-12.8.4.1-py3-none-win_amd64.whl",
            567544208, "47e9b82132fa8d2b4944e708049229601448aaad7e6f296f630f2d1a32de35af"),
        new("https://files.pythonhosted.org/packages/3d/90/0bd6e586701b3a890fd38aa71c387dab4883d619d6e5ad912ccbd05bfd67/nvidia_cudnn_cu12-9.10.2.21-py3-none-win_amd64.whl",
            692992268, "c6288de7d63e6cf62988f0923f96dc339cea362decb1bf5b3141883392a7d65e"),
        new("https://files.pythonhosted.org/packages/45/51/52a3d84baa2136cc8df15500ad731d74d3a1114d4c123e043cb608d4a32b/nvidia_cuda_nvrtc_cu12-12.8.93-py3-none-win_amd64.whl",
            73586838, "7a4b6b2904850fe78e0bd179c4b655c404d4bb799ef03ddc60804247099ae909"),
        new("https://files.pythonhosted.org/packages/7d/ec/ce1629f1e478bb5ccd208986b5f9e0316a78538dd6ab1d0484f012f8e2a1/nvidia_cufft_cu12-11.3.3.83-py3-none-win_amd64.whl",
            192216559, "7a64a98ef2a7c47f905aaf8931b69a3a43f27c55530c698bb2ed7c75c0b42cb7"),
        new("https://files.pythonhosted.org/packages/ed/d7/34f02dad2e30c31b10a51f6b04e025e5dd60e5f936af9045a9b858a05383/nvidia_nvjitlink_cu12-12.8.93-py3-none-win_amd64.whl",
            268553710, "bd93fbeeee850917903583587f4fc3a4eafa022e34572251368238ab5e6bd67f"),
        new("https://files.pythonhosted.org/packages/b9/75/70c05b2f3ed5be3bb30b7102b6eb78e100da4bbf6944fd6725c012831cab/nvidia_curand_cu12-10.3.9.90-py3-none-win_amd64.whl",
            62765309, "f149a8ca457277da854f89cf282d6ef43176861926c7ac85b2a0fbd237c587ec"),
        new("https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime.gpu.windows/1.24.4/microsoft.ml.onnxruntime.gpu.windows.1.24.4.nupkg",
            172417405, "e897a13d318483e71e1eef91005634846201ab50bc6a582ae913dc5a6ccc0240")
    ];
}
#endif
