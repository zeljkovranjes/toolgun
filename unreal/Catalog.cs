// toolgun-unreal list: every package of the source, its main asset's class,
// size and what the asset registry says of it (triangles, dimensions, frames),
// read from package headers only, in parallel. Cooked IoStore games carry no
// header registry data: their AssetRegistry.bin is read instead.
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text.Json;
using CUE4Parse.FileProvider.Objects;
using CUE4Parse.UE4.AssetRegistry;
using CUE4Parse.UE4.Assets;
using CUE4Parse.UE4.Objects.UObject;
using CUE4Parse.UE4.Readers;
using CUE4Parse.UE4.Versions;

namespace Toolgun.Unreal;

public sealed class Entry
{
    public required string Path;   // /Game/StarterContent/Props/SM_Chair
    public required string File;   // the provider's key
    public string Class = "";
    public long Size;
    public Dictionary<string, string> Tags = [];
    public string? Thumb;
}

public static class Catalog
{
    // Asset registry tags worth passing on, by the listing's own name.
    static readonly (string Tag, string Key)[] TagKeys =
    [
        ("Triangles", "tris"), ("Vertices", "verts"), ("LODs", "lods"), ("NaniteEnabled", "nanite"),
        ("NaniteTriangles", "nanite_tris"), ("NaniteFallbackPercent", "nanite_fallback"), ("HasHiResMesh", "hires"),
        ("Bones", "bones"), ("Dimensions", "dimensions"), ("Format", "format"), ("Materials", "materials"),
        ("Number of Frames", "frames"), ("NumberOfFrames", "frames"), ("SequenceLength", "seconds"),
        ("CollisionPrims", "collision"), ("MorphTargets", "morphs"),
    ];

    public static int Run(Source source, Options o)
    {
        var clock = Stopwatch.StartNew();
        var entries = Collect(source, o);
        var collect = clock.Elapsed.TotalSeconds;
        Directory.CreateDirectory(System.IO.Path.GetDirectoryName(o.Out)!);
        using (var stream = File.Create(o.Out))
        using (var w = new Utf8JsonWriter(stream, new JsonWriterOptions { Indented = false }))
        {
            w.WriteStartObject();
            w.WriteString("source", o.Source);
            w.WriteString("kind", source.Kind);
            w.WriteBoolean("cooked", source.Cooked);
            w.WriteString("engine", source.Engine);
            w.WriteString("root", source.Root);
            w.WriteBoolean("needs_mappings", source.NeedsMappings);
            w.WriteStartArray("missing_keys");
            foreach (var k in source.MissingKeys)
                w.WriteStringValue(k);
            w.WriteEndArray();
            w.WriteStartArray("notes");
            foreach (var n in source.Notes)
                w.WriteStringValue(n);
            w.WriteEndArray();
            w.WriteNumber("seconds", collect);
            w.WriteStartArray("assets");
            foreach (var e in entries)
            {
                w.WriteStartObject();
                w.WriteString("path", e.Path);
                w.WriteString("class", e.Class);
                w.WriteNumber("size", e.Size);
                foreach (var (tag, key) in TagKeys)
                    if (e.Tags.TryGetValue(tag, out var v))
                        w.WriteString(key, v);
                if (e.Thumb != null)
                    w.WriteString("thumb", e.Thumb);
                w.WriteEndObject();
            }
            w.WriteEndArray();
            w.WriteEndObject();
        }
        Console.Error.WriteLine($"toolgun-unreal: {entries.Count} assets in {collect:F2} s");
        return 0;
    }

    // The package path a provider key stands for: <Project>/Content/X is /Game/X,
    // Engine/Content/X is /Engine/X, .../Plugins/.../P/Content/X is /P/X.
    public static string PackagePath(string key, string projectName)
    {
        var dot = key.LastIndexOf('.');
        var p = dot > key.LastIndexOf('/') ? key[..dot] : key;
        var content = p.LastIndexOf("/Content/", StringComparison.OrdinalIgnoreCase);
        if (content < 0)
            return "/" + p;
        var root = p[..content];
        var rest = p[(content + "/Content/".Length)..];
        var mount = root.Contains('/') ? root[(root.LastIndexOf('/') + 1)..] : root;
        if (!root.Contains('/'))
            mount = root.Equals(projectName, StringComparison.OrdinalIgnoreCase) ? "Game" : root;
        return $"/{mount}/{rest}";
    }

    public static List<Entry> Collect(Source source, Options o)
    {
        var provider = source.Provider;
        var project = provider.ProjectName;
        var files = new List<GameFile>();
        foreach (var f in provider.Files.Values)
        {
            if (f.Extension is not ("uasset" or "umap"))
                continue;
            if (!source.Listed.Any(l => f.Path.StartsWith(l, StringComparison.OrdinalIgnoreCase)))
                continue;
            if (source.Cooked && f.Path.StartsWith("Engine/", StringComparison.OrdinalIgnoreCase))
                continue;
            if (f.Path.Contains("/__ExternalActors__/") || f.Path.Contains("/__ExternalObjects__/"))
                continue;
            files.Add(f);
        }
        var registry = source.Cooked ? ReadRegistry(source) : null;
        if (o.Thumbs != null)
            Directory.CreateDirectory(o.Thumbs);
        var results = new ConcurrentBag<Entry>();
        Parallel.ForEach(files, new ParallelOptions { MaxDegreeOfParallelism = o.Threads }, f =>
        {
            var e = new Entry { Path = PackagePath(f.Path, project), File = f.Path, Size = SizeOf(provider, f) };
            if (registry != null && registry.TryGetValue(e.Path, out var r))
            {
                e.Class = r.Class;
                e.Tags = r.Tags;
            }
            else
            {
                try
                {
                    ReadHeader(f, e, o.Thumbs);
                }
                catch (Exception x)
                {
                    e.Class = f.Extension == "umap" ? "World" : "";
                    if (Environment.GetEnvironmentVariable("TOOLGUN_UNREAL_TRACE") != null)
                        Console.Error.WriteLine($"{f.Path}: {x}");
                }
                if (e.Class == "" && source.Cooked)
                    e.Class = CookedClass(provider, f, e.Path);
            }
            results.Add(e);
        });
        var list = results.ToList();
        list.Sort((a, b) => string.CompareOrdinal(a.Path, b.Path));
        return list;
    }

    // The class of a cooked package's asset by its export map, for a game
    // without an AssetRegistry.bin; the asset is the one MainExport takes.
    static string CookedClass(CUE4Parse.FileProvider.Vfs.AbstractVfsFileProvider provider, GameFile f, string path)
    {
        try
        {
            var package = provider.LoadPackage(f);
            var stem = path[(path.LastIndexOf('/') + 1)..];
            var first = "";
            for (var i = 1; i <= package.ExportMapLength; i++)
            {
                var e = package.ResolvePackageIndex(new FPackageIndex(package, i));
                var cls = e?.Class?.Name.Text;
                if (e == null || cls is null or "MetaData" or "LevelScriptBlueprint" or "ObjectRedirector")
                    continue;
                if (e.Name.Text.Equals(stem, StringComparison.OrdinalIgnoreCase))
                    return cls;
                if (first == "" && e.Outer is ResolvedPackageObject)
                    first = cls;
            }
            return first;
        }
        catch (Exception x)
        {
            if (Environment.GetEnvironmentVariable("TOOLGUN_UNREAL_TRACE") != null)
                Console.Error.WriteLine($"{f.Path}: {x}");
            return "";
        }
    }

    static long SizeOf(CUE4Parse.FileProvider.Vfs.AbstractVfsFileProvider provider, GameFile f)
    {
        var size = f.Size;
        var stem = f.Path[..^f.Extension.Length];
        foreach (var ext in new[] { "uexp", "ubulk", "uptnl" })
            if (provider.Files.TryGetValue(stem + ext, out var extra))
                size += extra.Size;
        return size;
    }

    sealed record Registered(string Class, Dictionary<string, string> Tags);

    // The game's AssetRegistry.bin, by package path.
    static Dictionary<string, Registered>? ReadRegistry(Source source)
    {
        var provider = source.Provider;
        var file = provider.Files.Values.FirstOrDefault(f => f.Path.EndsWith("/AssetRegistry.bin", StringComparison.OrdinalIgnoreCase) && f.Path.Count(c => c == '/') == 1);
        if (file == null)
            return null;
        try
        {
            var state = new FAssetRegistryState(file.CreateReader());
            var map = new Dictionary<string, Registered>(StringComparer.OrdinalIgnoreCase);
            foreach (var a in state.PreallocatedAssetDataBuffers)
            {
                var package = a.PackageName.Text;
                var cls = a.AssetClass.Text;
                if (cls.Contains('.'))
                    cls = cls[(cls.LastIndexOf('.') + 1)..];
                // A map package's World wins over its other assets.
                if (map.TryGetValue(package, out var had) && had.Class == "World")
                    continue;
                if (map.ContainsKey(package) && !a.AssetName.Text.Equals(package[(package.LastIndexOf('/') + 1)..], StringComparison.OrdinalIgnoreCase))
                    continue;
                var tags = new Dictionary<string, string>();
                if (a.TagsAndValues != null)
                    foreach (var (k, v) in a.TagsAndValues)
                        tags[k.Text] = v;
                map[package] = new Registered(cls, tags);
            }
            return map;
        }
        catch (Exception e)
        {
            source.Notes.Add($"AssetRegistry.bin could not be read ({e.Message.Split('\n')[0]}): classes come from package headers.");
            return null;
        }
    }

    // A legacy package's header: its summary, then the asset registry data the
    // editor wrote (class and tags of each asset) and the thumbnails.
    static void ReadHeader(GameFile f, Entry e, string? thumbs)
    {
        var data = ReadHead(f);
        var Ar = new FByteArchive(f.Path, data, OwnVersions(f));
        var summary = new FPackageFileSummary(Ar);
        if (summary.AssetRegistryDataOffset > 0 && summary.AssetRegistryDataOffset < data.Length)
        {
            Ar.Position = summary.AssetRegistryDataOffset;
            var cooked = summary.PackageFlags.HasFlag(EPackageFlags.PKG_FilterEditorOnly);
            if (!cooked && summary.FileVersionUE >= CUE4Parse.UE4.Versions.EUnrealEngineObjectUE4Version.ASSETREGISTRY_DEPENDENCYFLAGS)
                Ar.Read<long>();
            var count = Ar.Read<int>();
            var stem = f.NameWithoutExtension;
            for (var i = 0; i < count && i < 64; i++)
            {
                var objectPath = Ar.ReadFString();
                var cls = Ar.ReadFString();
                var tagCount = Ar.Read<int>();
                var tags = new Dictionary<string, string>();
                for (var t = 0; t < tagCount; t++)
                {
                    var k = Ar.ReadFString();
                    tags[k] = Ar.ReadFString();
                }
                if (cls.Contains('.'))
                    cls = cls[(cls.LastIndexOf('.') + 1)..];
                var main = objectPath.Equals(stem, StringComparison.OrdinalIgnoreCase) || objectPath.EndsWith("." + stem, StringComparison.OrdinalIgnoreCase);
                if (e.Class == "" || main && e.Class != "World")
                {
                    e.Class = cls;
                    e.Tags = tags;
                }
            }
        }
        if (e.Class == "" && f.Extension == "umap")
            e.Class = "World";
        if (thumbs != null && summary.ThumbnailTableOffset > 0 && summary.ThumbnailTableOffset < data.Length)
        {
            Ar.Position = summary.ThumbnailTableOffset;
            var count = Ar.Read<int>();
            var offsets = new List<int>();
            for (var i = 0; i < count; i++)
            {
                Ar.ReadFString();
                Ar.ReadFString();
                offsets.Add(Ar.Read<int>());
            }
            if (offsets.Count > 0 && offsets[0] < data.Length)
            {
                Ar.Position = offsets[0];
                var width = Ar.Read<int>();
                var height = Ar.Read<int>();
                var size = Ar.Read<int>();
                if (width > 0 && height != 0 && size > 0 && Ar.Position + size <= data.Length)
                {
                    var bytes = Ar.ReadBytes(size);
                    var name = Exporter.FileId(e.Path) + ".jpg";
                    var target = System.IO.Path.Combine(thumbs, name);
                    Directory.CreateDirectory(System.IO.Path.GetDirectoryName(target)!);
                    // The editor compresses its BGRA pixels as if they were
                    // RGBA: red and blue come out swapped.
                    using (var image = SixLabors.ImageSharp.Image.Load<SixLabors.ImageSharp.PixelFormats.Rgba32>(bytes))
                    {
                        image.ProcessPixelRows(rows =>
                        {
                            for (var y = 0; y < rows.Height; y++)
                                foreach (ref var p in rows.GetRowSpan(y))
                                    (p.R, p.B) = (p.B, p.R);
                        });
                        SixLabors.ImageSharp.ImageExtensions.SaveAsJpeg(image, target, new SixLabors.ImageSharp.Formats.Jpeg.JpegEncoder { Quality = 90 });
                    }
                    e.Thumb = name;
                }
            }
        }
    }

    // The header part of a package: the whole .uasset of a cooked one; the
    // first part of an uncooked one, read again in full when the header
    // reaches past it.
    static byte[] ReadHead(GameFile f)
    {
        if (f is OsGameFile os && os.Size > 1 << 20)
        {
            using var stream = os.ActualFile.OpenRead();
            var head = new byte[1 << 20];
            var n = stream.Read(head, 0, head.Length);
            var Ar = new FByteArchive(f.Path, head, OwnVersions(f));
            var s = new FPackageFileSummary(Ar);
            var end = Math.Max(Math.Max(s.AssetRegistryDataOffset, s.ThumbnailTableOffset), s.TotalHeaderSize);
            if (end + (256 << 10) <= n)
                return head;
            return f.Read();
        }
        return f.Read();
    }

    // A copy of the package's versions for one read. Reading a summary fixes
    // its archive's version to the package's own; on the container the
    // provider shares among all packages of one engine version, the first
    // read fixed it for every later one. 5.6 spans several package versions,
    // so SKM_Quinn_Simple was read as an older 5.6 package (without its saved
    // hash) and failed, losing its class. Package copies them the same way.
    static VersionContainer? OwnVersions(GameFile f) =>
        f is VersionedGameFile v ? (VersionContainer)v.Versions.Clone() : null;
}
