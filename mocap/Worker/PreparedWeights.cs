using System.Buffers.Binary;
using System.Runtime.InteropServices;
using System.Text.Json;
using HumanoidMocap.EditorTools.Inference;

namespace HumanoidMocap.Worker;

// The same pinned manifest drives the CDN and this reader. A remote manifest
// cannot change which tensors are trusted. The original models stay intact.
internal sealed class PreparedWeights : IDisposable
{
    internal const string Lens = "MoGe-lens-Q-scaled.safetensors";
    internal const string Decoder = "HMR2-V-only.safetensors";
    internal const string Hmr = "HMR2-Radeon-Q-scaled.safetensors";
    internal const string Pose = "ViTPose-Radeon-Q-scaled.safetensors";
    const string Folder = "prepared";
    record FileSpec(long Bytes, string Sha256);
    record Manifest(string BaseUrl, Dictionary<string,FileSpec> Files);
    static readonly Manifest Pins = ReadManifest();
    static Manifest ReadManifest()
    {
        using var stream = typeof(PreparedWeights).Assembly.GetManifestResourceStream("weights.json")!;
        return JsonSerializer.Deserialize<Manifest>(stream, JsonSerializerOptions.Web)!;
    }

    internal static async Task Install(string root, bool radeon, CancellationToken token)
    {
        using var http = new HttpClient { Timeout = TimeSpan.FromHours(1) };
        string[] names = radeon ? [Lens, Decoder, Hmr, Pose] : [Lens, Decoder];
        foreach (var name in names)
        {
            token.ThrowIfCancellationRequested();
            var spec = Pins.Files[name];
            var path = Path.Combine(root, Folder, name);
            if (File.Exists(path))
            {
                if (new FileInfo(path).Length != spec.Bytes || !await ModelDownload.Matches(path, spec.Sha256, token))
                    throw new InvalidDataException($"Invalid prepared weights: {path}. Remove this file to download it again. Original models are unchanged.");
            }
            else await ModelDownload.Fetch(http, Pins.BaseUrl + name, path, spec.Bytes, spec.Sha256, Console.WriteLine, token);
            Console.WriteLine("Verified " + name);
        }
    }

    readonly FileStream file;
    readonly Dictionary<string,(long Offset, int Bytes)> entries = new(StringComparer.Ordinal);

    internal static PreparedWeights? Open(string checkpoint, string name)
    {
        var root = Directory.GetParent(Path.GetFullPath(checkpoint))?.Parent;
        if (root is null) return null;
        var path = Path.Combine(root.FullName, Folder, name);
        if (!File.Exists(path)) return null;
        var spec = Pins.Files[name];
        try
        {
            if (new FileInfo(path).Length != spec.Bytes || !FileChecksum.Matches(path, spec.Sha256))
                throw new InvalidDataException("checksum mismatch");
            return new PreparedWeights(path);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidDataException or JsonException)
        {
            Console.WriteLine($"Ignoring {name} ({ex.Message}); using the original model.");
            return null;
        }
    }

    // Only the four SHA-pinned little-endian FP32 SafeTensors files above.
    PreparedWeights(string path)
    {
        file = File.OpenRead(path);
        try
        {
            Span<byte> length = stackalloc byte[8];
            file.ReadExactly(length);
            long size = BinaryPrimitives.ReadInt64LittleEndian(length);
            if (size is <= 0 or > 65536) throw new InvalidDataException("Invalid tensor header size");
            var bytes = new byte[size];
            file.ReadExactly(bytes);
            using var header = JsonDocument.Parse(bytes);
            foreach (var item in header.RootElement.EnumerateObject())
            {
                if (item.Name == "__metadata__") continue;
                var offsets = item.Value.GetProperty("data_offsets");
                var start = offsets[0].GetInt64();
                var end = offsets[1].GetInt64();
                if (item.Value.GetProperty("dtype").GetString() != "F32" || start < 0 || end <= start || end > file.Length - size - 8)
                    throw new InvalidDataException("Invalid tensor extent");
                entries.Add(item.Name, (8 + size + start, checked((int)(end - start))));
            }
        }
        catch { file.Dispose(); throw; }
    }

    internal void Read(string name, Span<float> values)
    {
        var (offset, length) = entries[name];
        var bytes = MemoryMarshal.AsBytes(values);
        if (bytes.Length != length) throw new InvalidDataException("Unexpected tensor dimensions: " + name);
        file.Position = offset;
        file.ReadExactly(bytes);
    }

    public void Dispose() => file.Dispose();
}
