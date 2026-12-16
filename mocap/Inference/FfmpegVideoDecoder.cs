using System.ComponentModel;
using System.Diagnostics;
using HumanoidMocap.Worker;

namespace HumanoidMocap.EditorTools.Inference;

/// <summary>Decode the first video track in presentation order, with the display transform applied.
/// One RGBA frame per sample, never a fixed-rate conversion: the MP4 table supplies each frame's time.</summary>
internal sealed class FfmpegVideoDecoder : IDisposable
{
    public const string ImplementationVersion = "ffmpeg-rgba-mp4-v1";
    readonly Mp4Metadata metadata;
    readonly Process process;
    readonly CancellationTokenRegistration stop;
    readonly CancellationToken cancellation;
    readonly int stride;
    readonly int[]? samples;
    int index, sample;
    string? error;

    public FfmpegVideoDecoder(string video, CancellationToken cancellation, double start = 0, int stride = 1,
        IReadOnlyList<double>? sampleTimes = null)
    {
        cancellation.ThrowIfCancellationRequested();
        ArgumentOutOfRangeException.ThrowIfLessThan(stride, 1);
        this.cancellation = cancellation;
        this.stride = stride;
        metadata = Mp4Metadata.Read(video);
        index = Array.BinarySearch(metadata.Times, start);
        if (index < 0) index = ~index;

        // Match Mp4Metadata's sorted sample table, including B-frames and variable frame rates. Trim by
        // sample rather than an approximate seek; only selected frames cross the pipe in full resolution.
        var filters = FormattableString.Invariant($"trim=start_frame={index}");
        if (sampleTimes is not null)
        {
            // Lens estimation needs a handful of pictures spread over the whole clip. Avoid sending
            // every intervening full-resolution image through the pipe.
            samples = sampleTimes.Select(time => Array.BinarySearch(metadata.Times, time)).ToArray();
            if (samples.Length == 0 || samples[0] != index || samples.Any(i => i < 0))
                throw new InvalidDataException("Lens samples do not match the video timestamps.");
            filters += ",select=" + string.Join('+', samples.Select(i => FormattableString.Invariant($"eq(n\\,{i-index})")));
        }
        else if (stride > 1) filters += FormattableString.Invariant($",select=not(mod(n\\,{stride}))");
        filters += FormattableString.Invariant($",scale={metadata.Width}:{metadata.Height}");
        var info = new ProcessStartInfo(FfmpegRuntime.Ensure(cancellation).GetAwaiter().GetResult())
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            ArgumentList =
            {
                "-nostdin", "-hide_banner", "-loglevel", "error", "-xerror", "-ignore_editlist", "1",
                "-i", Path.GetFullPath(video), "-map", "0:v:0", "-vf", filters, "-fps_mode", "passthrough",
                "-pix_fmt", "rgba", "-threads:v", "1", "-f", "rawvideo", "pipe:1"
            }
        };
        try
        {
            process = Process.Start(info) ?? throw new IOException("Could not start FFmpeg.");
        }
        catch (Win32Exception ex)
        {
            throw new IOException($"Cannot run FFmpeg at {info.FileName}: {ex.Message}", ex);
        }
        // Drain errors concurrently with stdout; keep the first useful diagnostic, not a whole log.
        process.ErrorDataReceived += (_, e) => { if (!string.IsNullOrWhiteSpace(e.Data)) error ??= e.Data; };
        process.BeginErrorReadLine();
        stop = cancellation.Register(Stop);
    }

    public DecodedVideoFrame? Read()
    {
        cancellation.ThrowIfCancellationRequested();
        if (index >= metadata.Times.Length) return null;
        var rgba = GC.AllocateUninitializedArray<byte>(checked(metadata.Width * metadata.Height * 4));
        var read = process.StandardOutput.BaseStream.ReadAtLeast(rgba, rgba.Length, throwOnEndOfStream: false);
        cancellation.ThrowIfCancellationRequested();
        if (read != rgba.Length)
        {
            process.WaitForExit();
            cancellation.ThrowIfCancellationRequested();
            if (process.ExitCode != 0 || read != 0)
                throw new InvalidDataException($"FFmpeg failed to decode frame {index}: {error ?? "incomplete RGBA frame"}");
            return null;
        }
        var time = metadata.Times[index];
        if (samples is null) index += stride;
        else index = ++sample < samples.Length ? samples[sample] : metadata.Times.Length;
        return new(rgba, metadata.Width, metadata.Height, time);
    }

    void Stop()
    {
        try { if (!process.HasExited) process.Kill(); }
        catch (InvalidOperationException) { } // Exited between HasExited and Kill.
    }

    public void Dispose()
    {
        stop.Dispose();
        Stop();
        process.WaitForExit();
        process.Dispose();
    }
}
