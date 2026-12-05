// toolgun-unreal export: writes the listed assets and, unless
// --no-dependencies, what they use (a mesh's materials, a material's
// textures, a map's meshes), each once. Output.cs describes the files.
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text.Json;
using CUE4Parse.UE4.Assets;
using CUE4Parse.UE4.Assets.Exports;

namespace Toolgun.Unreal;

// Package paths as Unreal writes them (/Game/A/B), from an object's path in
// the provider (UETest/Content/A/B.B or /Game/A/B.B:Sub).
public static class Paths
{
    public static string Project = "";

    public static string Package(string objectPath)
    {
        var p = objectPath;
        var colon = p.IndexOf(':');
        if (colon > 0)
            p = p[..colon];
        var dot = p.LastIndexOf('.');
        if (dot > p.LastIndexOf('/'))
            p = p[..dot];
        return p.StartsWith('/') ? p : Catalog.PackagePath(p, Project);
    }
}

public static class Exporter
{
    // An asset's file stem in the output: its package path without the
    // leading slash (/Game/A/B is Game/A/B).
    public static string FileId(string packagePath) => packagePath.TrimStart('/');

    public static int Run(Source source, Options o)
    {
        if (o.Assets == null)
            throw new UserError("export needs --assets LIST (one package path per line)");
        var wanted = File.ReadAllLines(o.Assets).Select(l => l.Trim()).Where(l => l != "").ToList();
        Directory.CreateDirectory(o.Out);
        Paths.Project = source.Provider.ProjectName;
        var session = new Session(source, o);
        var clock = Stopwatch.StartNew();
        foreach (var path in wanted)
            session.Enqueue(path, true);
        session.Drain();
        Console.Error.WriteLine($"toolgun-unreal: exported {session.Done} assets in {clock.Elapsed.TotalSeconds:F2} s");
        return session.Failed > 0 && session.Done == 0 ? 1 : 0;
    }
}

// One export run: a queue of package paths, written in parallel waves (an
// asset's dependencies are found while it is written and queued for the next
// wave), each reported as one JSON line on stdout.
public sealed class Session(Source source, Options o)
{
    public readonly Source Source = source;
    public readonly Options Options = o;
    readonly ConcurrentDictionary<string, bool> _seen = new(StringComparer.OrdinalIgnoreCase);
    ConcurrentQueue<(string Path, bool Asked)> _queue = new();
    readonly object _stdout = new();
    public int Done;
    public int Failed;

    public void Enqueue(string path, bool asked = false)
    {
        if (string.IsNullOrEmpty(path) || path.StartsWith("/Script/"))
            return;
        path = Paths.Package(path);
        if (!asked && !Options.Dependencies)
            return;
        if (_seen.TryAdd(path, true))
            _queue.Enqueue((path, asked));
    }

    public void Drain()
    {
        while (!_queue.IsEmpty)
        {
            var wave = _queue.ToArray();
            _queue = new ConcurrentQueue<(string, bool)>();
            Parallel.ForEach(wave, new ParallelOptions { MaxDegreeOfParallelism = Options.Threads }, item => ExportOne(item.Path, item.Asked));
        }
    }

    void ExportOne(string path, bool asked)
    {
        var report = new Report { Path = path, Asked = asked };
        var clock = Stopwatch.StartNew();
        try
        {
            var package = Source.Provider.LoadPackage(path);
            var main = MainExport(package, path);
            if (main == null)
                report.Error = "the package holds no asset";
            else
            {
                report.Class = main.ExportType;
                Writers.Write(this, package, main, report);
            }
        }
        catch (UserError e)
        {
            report.Error = e.Message;
        }
        catch (Exception e)
        {
            report.Error = e.GetType().Name + ": " + e.Message.Split('\n')[0];
            if (Environment.GetEnvironmentVariable("TOOLGUN_UNREAL_TRACE") != null)
                Console.Error.WriteLine($"{path}: {e}");
        }
        report.Seconds = clock.Elapsed.TotalSeconds;
        if (report.Error != null)
            Interlocked.Increment(ref Failed);
        else
            Interlocked.Increment(ref Done);
        var line = report.ToJson();
        lock (_stdout)
            Console.Out.WriteLine(line);
    }

    // The package's asset: the export named after the package, else its first
    // public export that is not a helper (metadata, thumbnails, bulk data). A
    // level's script blueprint shares the level's name; its World is the asset.
    public static UObject? MainExport(IPackage package, string path)
    {
        var stem = path[(path.LastIndexOf('/') + 1)..];
        UObject? first = null;
        foreach (var lazy in package.ExportsLazy)
        {
            UObject e;
            try
            {
                e = lazy.Value;
            }
            catch (Exception)
            {
                continue;
            }
            if (e.Name.Equals(stem, StringComparison.OrdinalIgnoreCase) && e.ExportType is not ("MetaData" or "LevelScriptBlueprint"))
                return e;
            if (first == null && e.Outer is ResolvedPackageObject && e.ExportType is not ("MetaData" or "ObjectRedirector" or "StaticMeshDescriptionBulkData"))
                first = e;
        }
        return first;
    }

    public string OutPath(string packagePath, string suffix)
    {
        var p = Path.Combine(Options.Out, Exporter.FileId(packagePath) + suffix);
        Directory.CreateDirectory(Path.GetDirectoryName(p)!);
        return p;
    }
}

// What one exported asset gave: its files (relative to --out), the assets it
// uses, and what of it could not be carried over.
public sealed class Report
{
    public required string Path;
    public bool Asked;
    public string Class = "";
    public string? Error;
    public double Seconds;
    public readonly List<string> Files = [];
    public readonly List<string> Uses = [];
    public readonly List<string> Warnings = [];

    public string ToJson()
    {
        using var stream = new MemoryStream();
        using (var w = new Utf8JsonWriter(stream))
        {
            w.WriteStartObject();
            w.WriteString("path", Path);
            w.WriteBoolean("asked", Asked);
            w.WriteString("class", Class);
            if (Error != null)
                w.WriteString("error", Error);
            w.WriteNumber("seconds", Math.Round(Seconds, 4));
            w.WriteStartArray("files");
            foreach (var f in Files)
                w.WriteStringValue(f);
            w.WriteEndArray();
            w.WriteStartArray("uses");
            foreach (var u in Uses)
                w.WriteStringValue(u);
            w.WriteEndArray();
            w.WriteStartArray("warnings");
            foreach (var x in Warnings)
                w.WriteStringValue(x);
            w.WriteEndArray();
            w.WriteEndObject();
        }
        return System.Text.Encoding.UTF8.GetString(stream.ToArray());
    }
}
