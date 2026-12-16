using System.ComponentModel;
using System.Diagnostics;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Security.Cryptography;

namespace HumanoidMocap.Worker;

internal static class FfmpegRuntime
{
    const string Release = "b6.1.1";
    const UnixFileMode Private = UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute;
    static readonly string Name = OperatingSystem.IsWindows() ? "ffmpeg.exe" : "ffmpeg";
    static readonly Package? Build = SelectBuild();
    static readonly Lazy<string?> SystemDecoder = new(OnPath);

    // Pin both assets from eugeneware/ffmpeg-static: the gzip for transport and the raw
    // executable for checking the installed copy without trusting a writable checksum file.
    sealed record Package(string Platform, long Bytes, string ArchiveHash, string BinaryHash);

    static Package? SelectBuild() => RuntimeInformation.ProcessArchitecture switch
    {
        Architecture.X64 when OperatingSystem.IsLinux() => new("linux-x64", 29354986,
            "bfe8a8fc511530457b528c48d77b5737527b504a3797a9bc4866aeca69c2dffa",
            "e7e7fb30477f717e6f55f9180a70386c62677ef8a4d4d1a5d948f4098aa3eb99"),
        Architecture.X64 when OperatingSystem.IsWindows() => new("win32-x64", 29581307,
            "8883a3dffbd0a16cf4ef95206ea05283f78908dbfb118f73c83f4951dcc06d77",
            "04e1307997530f9cf2fe35cba2ca7e8875ca91da02f89d6c7243df819c94ad00"),
        Architecture.Arm64 when OperatingSystem.IsMacOS() => new("darwin-arm64", 19246198,
            "8923876afa8db5585022d7860ec7e589af192f441c56793971276d450ed3bbfa",
            "a90e3db6a3fd35f6074b013f948b1aa45b31c6375489d39e572bea3f18336584"),
        _ => null
    };

    static string? RuntimeFolder(Package build)
    {
        var data = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData, Environment.SpecialFolderOption.DoNotVerify);
        return Path.IsPathFullyQualified(data) ? Path.Combine(data, "toolgun", "mocap", $"ffmpeg-{Release}-{build.Platform}") : null;
    }

    [DllImport("libc", EntryPoint = "access")]
    static extern int Access(string path, int mode);

    static bool Executable(string path) => File.Exists(path) && (OperatingSystem.IsWindows() || Access(path, 1 /* X_OK */) == 0);

    static string? OnPath()
    {
        var path = Environment.GetEnvironmentVariable("PATH");
        if (path is null) return null;
        foreach (var entry in path.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
        {
            var directory = OperatingSystem.IsWindows() ? entry.Trim('"') : entry;
            if (!Path.IsPathFullyQualified(directory)) continue;
            var candidate = Path.Combine(directory, Name);
            if (Executable(candidate) && SupportsVideo(candidate)) return candidate;
        }
        return null;
    }

    // Both decode paths need -fps_mode (5.1+) and RGBA pipes. Probe once per
    // worker instead of parsing distro-specific versions or rejecting git builds.
    static bool SupportsVideo(string path)
    {
        var info = new ProcessStartInfo(path)
        {
            UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
            ArgumentList =
            {
                "-nostdin", "-loglevel", "error", "-f", "rawvideo", "-pixel_format", "rgba",
                "-video_size", "2x2", "-i", "pipe:0", "-vf", "scale=2:2,showinfo=checksum=0",
                "-fps_mode", "passthrough", "-pix_fmt", "rgba", "-threads:v", "1", "-f", "rawvideo", "pipe:1"
            }
        };
        try
        {
            using var process = Process.Start(info);
            if (process is null) return false;
            Span<byte> frame = stackalloc byte[16];
            frame.Fill(0x80);
            process.StandardInput.BaseStream.Write(frame);
            process.StandardInput.Close();
            if (!process.WaitForExit(3000))
            {
                process.Kill(entireProcessTree: true);
                return false;
            }
            if (process.ExitCode != 0) return false;
            Span<byte> output = stackalloc byte[16];
            process.StandardOutput.BaseStream.ReadExactly(output);
            return output.SequenceEqual(frame);
        }
        catch (Exception error) when (error is Win32Exception or IOException) { return false; }
    }

    internal static bool Available
    {
        get
        {
            if (SystemDecoder.Value != null) return true;
            if (Build is null || RuntimeFolder(Build) is not { } folder) return false;
            var path = Path.Combine(folder, Name);
            try { return Executable(path) && Verified(path, Build, CancellationToken.None).GetAwaiter().GetResult(); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }
        }
    }

    static async Task<bool> Verified(string path, Package build, CancellationToken token)
    {
        // A read-only status probe must not block atomic replacement of a bad cache on Windows.
        using var file = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
        var hash = await SHA256.HashDataAsync(file, token).ConfigureAwait(false);
        return Convert.ToHexStringLower(hash) == build.BinaryHash;
    }

    internal static async Task<string> Ensure(CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (SystemDecoder.Value is { } existing) return existing;
        if (Build is null) throw new PlatformNotSupportedException("Automatic FFmpeg setup is not available on this platform. Put FFmpeg 5.1 or newer on PATH.");
        var folder = RuntimeFolder(Build) ?? throw new IOException("Cannot locate the user data folder for FFmpeg.");
        if (OperatingSystem.IsWindows()) Directory.CreateDirectory(folder);
        else Directory.CreateDirectory(folder, Private);

        using var installLock = await Lock(Path.Combine(folder, "install.lock"), token);
        var path = Path.Combine(folder, Name);
        if (!File.Exists(path) || !await Verified(path, Build, token))
            await Install(folder, path, Build, token);
        else if (!OperatingSystem.IsWindows() && !Executable(path))
            File.SetUnixFileMode(path, Private);
        token.ThrowIfCancellationRequested();
        if (!Executable(path)) throw new IOException($"Cannot execute {path}. Check permissions or put FFmpeg 5.1 or newer on PATH.");
        return path;
    }

    // Preview and capture can be separate processes. Keep the lock file in place: only the
    // open handle owns the lock, so even terminating a preview mid-download releases it.
    static async Task<FileStream> Lock(string path, CancellationToken token)
    {
        // Windows ERROR_SHARING_VIOLATION, or EWOULDBLOCK on Linux/macOS.
        var busy = OperatingSystem.IsWindows() ? unchecked((int)0x80070020) : OperatingSystem.IsMacOS() ? 35 : 11;
        while (true)
        {
            token.ThrowIfCancellationRequested();
            try { return File.Open(path, FileMode.OpenOrCreate, FileAccess.Write, FileShare.None); }
            catch (IOException error) when (error.HResult == busy)
            {
                await Task.Delay(100, token);
            }
        }
    }

    static async Task Install(string folder, string path, Package build, CancellationToken token)
    {
        var name = $"ffmpeg-{build.Platform}.gz";
        var archive = Path.Combine(folder, name);
        var staging = path + ".unpacking";
        // If interrupted after the download, let Fetch recheck the completed archive too.
        if (File.Exists(archive)) File.Move(archive, archive + ".partial", true);
        using var http = new HttpClient();
        var url = $"https://github.com/eugeneware/ffmpeg-static/releases/download/{Release}/{name}";
        // Preview stdout is a binary protocol, not a progress stream.
        await ModelDownload.Fetch(http, url, archive, build.Bytes, build.ArchiveHash, static _ => { }, token);
        File.Delete(staging);
        try
        {
            await using (var input = new GZipStream(File.OpenRead(archive), CompressionMode.Decompress))
            await using (var output = new FileStream(staging, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                await input.CopyToAsync(output, token);
            if (!await Verified(staging, build, token))
                throw new InvalidDataException("The unpacked FFmpeg executable did not match its pinned checksum.");
            token.ThrowIfCancellationRequested();
            if (!OperatingSystem.IsWindows()) File.SetUnixFileMode(staging, Private);
            File.Move(staging, path, true);
            File.Delete(archive);
            File.Delete(archive + ".sha256");
        }
        finally { File.Delete(staging); }
    }
}
