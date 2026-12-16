using System.Diagnostics;
using HumanoidMocap.Core;

namespace HumanoidMocap.Worker;

internal static class VisionBenchmark
{
    // Use the capture graphs, their actual batch sizes and identical normalized input on both providers.
    // No video is opened, and model conversion, session creation and warmup are outside the timing.
    internal static ProviderSample[] Measure(string models, CancellationToken token)
    {
        if (GpuBackbone.Device == null) throw new InvalidOperationException("No ONNX graphics adapter available.");
        return [Run("vitpose/vitpose-h-multi-coco.pth", VisionModel.Kind.VitPoseHeatmaps, 2),
                Run("hmr2/hmr2.ckpt", VisionModel.Kind.Hmr2Features, 4)];

        ProviderSample Run(string path, VisionModel.Kind kind, int batch)
        {
            using var model = new VisionModel(Path.Combine(models, path), kind, token,
                gpuCache: Path.Combine(models, "gpu"), batch: batch);
            if (GpuBackbone.Device == null) throw new InvalidOperationException($"Could not start accelerated {kind}.");
            var random = new Random(73);
            var images = new float[batch][];
            for (int i = 0; i < batch; ++i)
            {
                images[i] = new float[3 * 256 * 192];
                foreach (ref float value in images[i].AsSpan()) value = random.NextSingle() * 4 - 2;
            }
            var times = new double[5];
            float[][] outputs = [];
            for (int i = -2; i < times.Length; i++)
            {
                token.ThrowIfCancellationRequested();
                var start = Stopwatch.GetTimestamp();
                outputs = model.RunBatch(images, token);
                if (i >= 0) times[i] = Stopwatch.GetElapsedTime(start).TotalMilliseconds;
                if (GpuBackbone.Device == null) throw new InvalidOperationException($"Lost acceleration for {kind}.");
            }
            Array.Sort(times);
            return new(times[times.Length / 2], outputs.SelectMany(row => row).ToArray());
        }
    }
}
