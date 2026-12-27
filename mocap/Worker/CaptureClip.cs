using System.ComponentModel;
using System.Diagnostics;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using HumanoidMocap.Core.Maths;
using HumanoidMocap.Core.Motion;
using HumanoidMocap.EditorTools;
using HumanoidMocap.EditorTools.Inference;

namespace HumanoidMocap.Worker;

// The editor and export both index the capture samples, not nominal FPS or raw
// decoder frames. An exclusive end also represents the last frame unambiguously.
internal static class CaptureClip
{
    internal const int VideoLimit = GvhmrTemporalNetwork.MaximumFrames;

    internal static void CheckRange((int First, int After) range, int count, int limit = 0)
    {
        if (range.First < 0 || range.After > count || range.First >= range.After)
            throw new ArgumentException("The range is outside this recording. Reopen the source and select the clip again.");
        if (limit > 0 && range.After - range.First > limit)
            throw new ArgumentException($"Select at most {limit:N0} capture frames.");
    }

    // The worker owns this freshly parsed document. Keep original timestamps so
    // camera and object tracks and the link to the source video stay aligned.
    internal static void Trim(MotionDocument motion, (int First, int After) range)
    {
        CheckRange(range, motion.Frames.Count);
        if (range.First == 0 && range.After == motion.Frames.Count) return;
        motion.Frames.RemoveRange(range.After, motion.Frames.Count - range.After);
        motion.Frames.RemoveRange(0, range.First);
        foreach (var track in motion.StationaryJoints)
            track.Probability = track.Probability[range.First..range.After];
        var start = motion.Frames[0].Time;
        var end = motion.Frames[^1].Time;
        foreach (var camera in motion.Cameras) ClipTrack(camera.Frames, start, end);
        foreach (var prop in motion.Objects) ClipTrack(prop.Frames, start, end);
        motion.Contacts.RemoveAll(c => c.End < start || c.Start > end);
        foreach (var contact in motion.Contacts)
        {
            contact.Start = Math.Max(contact.Start, start);
            contact.End = Math.Min(contact.End, end);
            InsertBoundary(contact.TargetKeys, contact.Start);
            InsertBoundary(contact.TargetKeys, contact.End);
            contact.TargetKeys.RemoveAll(k => k.Time < contact.Start || k.Time > contact.End);
        }
        motion.Corrections.RemoveAll(c => c.End < start || c.Start > end);
        foreach (var correction in motion.Corrections)
        {
            correction.Start = Math.Max(correction.Start, start);
            correction.End = Math.Min(correction.End, end);
        }
    }

    // Independently sampled tracks need the bracketing keys for interpolation.
    static void ClipTrack(List<MotionFrame> frames, double start, double end)
    {
        var last = frames.FindIndex(f => f.Time >= end);
        if (last >= 0) frames.RemoveRange(last + 1, frames.Count - last - 1);
        var first = frames.FindLastIndex(f => f.Time <= start);
        if (first > 0) frames.RemoveRange(0, first);
    }

    static void InsertBoundary(List<ContactTargetKey> keys, double time)
    {
        var next = keys.FindIndex(k => k.Time >= time);
        if (next <= 0 || keys[next].Time == time) return;
        var a = keys[next - 1];
        var b = keys[next];
        var t = (float)((time - a.Time) / (b.Time - a.Time));
        keys.Insert(next, new() { Time = time, Position = MotionDocument.A(Vector3.Lerp(
            MotionDocument.V(a.Position), MotionDocument.V(b.Position), t)) });
    }

    // Private local pipe to the GUI. The header is count, width, height, limit,
    // sample times plus the end time. Width zero denotes a pose: height parents
    // follow. Requests are single frame indices; responses are length-prefixed
    // RGBA or world XYZ. Negative counts/lengths introduce a UTF-8 error.
    internal static int Preview(string path, CancellationToken token)
    {
        using var output = new BinaryWriter(new BufferedStream(Console.OpenStandardOutput(), 65536));
        using var input = new BinaryReader(Console.OpenStandardInput());
        try
        {
            if (path.EndsWith(".hmotion", StringComparison.OrdinalIgnoreCase))
            {
                var motion = MotionDocument.Parse(File.ReadAllBytes(path));
                var world = new XForm[motion.Bones.Count];
                var points = new Vector3[world.Length];
                output.Write(motion.Frames.Count);
                output.Write(0);
                output.Write(world.Length);
                output.Write(0);
                var origin = motion.Frames[0].Time;
                foreach (var frame in motion.Frames) output.Write(frame.Time - origin);
                output.Write(motion.Frames[^1].Time - origin + 1 / motion.SourceFps);
                foreach (var bone in motion.Bones) output.Write(bone.Parent);
                output.Flush();
                for (var index = input.ReadInt32(); index >= 0; index = input.ReadInt32())
                {
                    var frame = motion.Frames[index];
                    for (var j = 0; j < world.Length; j++)
                    {
                        var local = new XForm(MotionDocument.V(frame.Positions[j]), MotionDocument.Q(frame.Rotations[j]));
                        var parent = motion.Bones[j].Parent;
                        world[j] = parent < 0 ? local : XForm.Compose(world[parent], local);
                        points[j] = world[j].Pos;
                    }
                    WriteFrame(output, MemoryMarshal.AsBytes(points.AsSpan()));
                }
            }
            else
            {
                var metadata = PrefetchedFrames.Metadata(path);
                var stride = metadata.CaptureStride;
                var count = (metadata.Times.Length - 1) / stride + 1;
                using var preview = new VideoPreview(path, metadata, stride, token);
                output.Write(count);
                output.Write(preview.Width);
                output.Write(preview.Height);
                output.Write(VideoLimit);
                for (var i = 0; i < count; i++) output.Write(metadata.Times[i * stride]);
                output.Write(metadata.Duration);
                output.Flush();
                for (var index = input.ReadInt32(); index >= 0; index = input.ReadInt32())
                    WriteFrame(output, preview.Read(index));
            }
            return 0;
        }
        catch (EndOfStreamException) { return 0; } // The editor closed its pipe.
        catch (OperationCanceledException) when (token.IsCancellationRequested) { return 130; }
        catch (Exception error)
        {
            var message = Encoding.UTF8.GetBytes(error.Message);
            output.Write(-message.Length);
            output.Write(message);
            return 1;
        }
    }

    static void WriteFrame(BinaryWriter output, ReadOnlySpan<byte> bytes)
    {
        output.Write(bytes.Length);
        output.Write(bytes);
        output.Flush();
    }

    // Keep FFmpeg and a single downscaled buffer for sequential playback. The
    // pipe provides backpressure while paused. Only jumps restart the decoder.
    sealed class VideoPreview(string path, Mp4Metadata metadata, int stride, CancellationToken token) : IDisposable
    {
        static int Scaled(int dimension, Mp4Metadata video) => Math.Max(1, (int)Math.Round(
            dimension * Math.Min(1, 960d / Math.Max(video.Width, video.Height))));
        public int Width { get; } = Scaled(metadata.Width, metadata);
        public int Height { get; } = Scaled(metadata.Height, metadata);
        byte[]? pixels;
        string? executable;
        Process? process;
        CancellationTokenRegistration stop;
        int next;
        double origin;
        string? error;

        public byte[] Read(int index)
        {
            token.ThrowIfCancellationRequested();
            if (process == null || index < next || index - next > 12) Seek(index);
            pixels ??= GC.AllocateUninitializedArray<byte>(Width * Height * 4);
            while (next <= index)
            {
                if (process!.StandardOutput.BaseStream.ReadAtLeast(pixels, pixels.Length, false) != pixels.Length)
                {
                    process.WaitForExit();
                    token.ThrowIfCancellationRequested();
                    throw new InvalidDataException(error ?? $"FFmpeg could not decode capture frame {next}.");
                }
                next++;
            }
            return pixels;
        }

        void Seek(int index)
        {
            Dispose();
            executable ??= FfmpegRuntime.Ensure(token).GetAwaiter().GetResult();
            var info = new ProcessStartInfo(executable)
            {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardOutput = true, RedirectStandardError = true,
                ArgumentList = { "-nostdin", "-nostats", "-hide_banner", "-loglevel", index == 0 ? "info" : "error",
                    "-ignore_editlist", "1" }
            };
            if (index > 0)
            {
                // Seek between adjacent RAW samples, not half a nominal capture
                // frame. A B-frame or an earlier audio track may offset video PTS.
                var i = index * stride;
                var mid = (metadata.Times[i - 1] + metadata.Times[i]) * .5 - metadata.Times[0];
                info.ArgumentList.Add("-ss");
                info.ArgumentList.Add((origin + mid).ToString("F6"));
            }
            var filters = stride > 1 ? $"select=not(mod(n\\,{stride}))," : "";
            filters += $"scale={Width}:{Height}:flags=fast_bilinear";
            if (index == 0) filters += ",settb=AVTB,showinfo=checksum=0";
            foreach (var arg in new[] { "-i", path, "-map", "0:v:0", "-vf", filters, "-fps_mode", "passthrough",
                "-pix_fmt", "rgba", "-threads:v", "1", "-f", "rawvideo", "pipe:1" }) info.ArgumentList.Add(arg);
            try { process = Process.Start(info) ?? throw new IOException("Could not start FFmpeg."); }
            catch (Win32Exception ex) { throw new IOException($"Cannot run FFmpeg at {executable}: {ex.Message}", ex); }
            error = null;
            var originRead = false;
            process.ErrorDataReceived += (_, e) =>
            {
                if (e.Data is not { } line) return;
                if (index != 0) { error ??= line; return; }
                if (originRead || !line.Contains("showinfo")) return;
                var start = line.IndexOf(" pts:", StringComparison.Ordinal);
                var end = line.IndexOf(" pts_time:", StringComparison.Ordinal);
                if (start >= 0 && end > start + 5 && long.TryParse(line.AsSpan(start + 5, end - start - 5), out var pts))
                {
                    origin = pts / 1e6;
                    originRead = true;
                }
            };
            process.BeginErrorReadLine();
            stop = token.Register(Stop);
            next = index;
        }

        void Stop()
        {
            if (process == null) return;
            try { if (!process.HasExited) process.Kill(); }
            catch (InvalidOperationException) { } // Exited during the check.
        }

        public void Dispose()
        {
            if (process == null) return;
            stop.Dispose();
            Stop();
            process.WaitForExit();
            process.Dispose();
            process = null;
        }
    }
}
