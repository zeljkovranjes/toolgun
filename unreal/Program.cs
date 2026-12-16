// toolgun-unreal: reads Unreal Engine content for toolgun's Unreal importer.
//
//   toolgun-unreal list   SOURCE --out CATALOG.json [--thumbs DIR] [options]
//   toolgun-unreal export SOURCE --out DIR --assets LIST.txt [options]
//
// SOURCE is an Unreal project or a folder of its content (uncooked .uasset and
// .umap), or a cooked game's folder or one of its .pak or .utoc files. Options:
//   --engine X.Y          the engine version of a cooked game (found from its
//                         executable when left out)
//   --engine-dir DIR      an engine's Engine folder, for /Engine/ content an
//                         uncooked project uses (found above SOURCE when left out)
//   --aes [GUID:]0xKEY    a key for encrypted containers (repeatable)
//   --mappings FILE       a .usmap for cooked games with unversioned properties
//   --tool-dir DIR        where the Oodle library is kept (downloaded on first use)
//   --threads N           parallel decoding (all cores by default)
//   --nanite fallback|source|both
//                         which geometry a Nanite mesh gives: its fallback mesh,
//                         its full-detail source, or both (fallback by default)
// list writes the catalog (every package: class, size, triangles where cheap)
// and, with --thumbs, the thumbnails an editor stored in uncooked packages.
// export writes each listed asset (one package path per line) and what it
// uses, as described in Output.cs; one JSON line per asset goes to stdout.
using System.Globalization;
using System.Text;

namespace Toolgun.Unreal;

public sealed class Options
{
    public string Command = "";
    public string Source = "";
    public string Out = "";
    public string? Assets;
    public string? Thumbs;
    public string? Engine;
    public string? EngineDir;
    public readonly List<string> Keys = [];
    public string? Mappings;
    public string? ToolDir;
    public int Threads = Environment.ProcessorCount;
    public string Nanite = "fallback";
    public bool Dependencies = true;
}

public static class Program
{
    public static int Main(string[] args)
    {
        CultureInfo.DefaultThreadCurrentCulture = CultureInfo.InvariantCulture;
        CultureInfo.CurrentCulture = CultureInfo.InvariantCulture;
        Console.OutputEncoding = new UTF8Encoding(false);
        if (!Parse(args, out var o, out var error))
        {
            Console.Error.WriteLine($"toolgun-unreal: {error}");
            return 2;
        }
        CUE4Parse.UE4.Assets.ObjectTypeRegistry.RegisterClass("StaticMeshDescriptionBulkData", typeof(UMeshDescriptionBulkData));
        try
        {
            using var source = Source.Open(o);
            return o.Command switch
            {
                "list" => Catalog.Run(source, o),
                "export" => Exporter.Run(source, o),
                "dump" => Dump.Run(source, o),
                _ => 2,
            };
        }
        catch (Exception e) when (e is UserError or IOException or UnauthorizedAccessException)
        {
            Console.Error.WriteLine($"toolgun-unreal: {e.Message}");
            return 1;
        }
    }

    static bool Parse(string[] args, out Options o, out string error)
    {
        o = new Options();
        error = "";
        if (args.Length < 2 || args[0] is not ("list" or "export" or "dump"))
        {
            error = "usage: toolgun-unreal list|export SOURCE --out PATH [options]";
            return false;
        }
        o.Command = args[0];
        o.Source = Path.GetFullPath(args[1]);
        for (var i = 2; i < args.Length; i++)
        {
            var flag = args[i];
            if (flag == "--no-dependencies")
            {
                o.Dependencies = false;
                continue;
            }
            if (i + 1 >= args.Length)
            {
                error = $"{flag} needs a value";
                return false;
            }
            var value = args[++i];
            if (string.IsNullOrWhiteSpace(value) || value.StartsWith("--", StringComparison.Ordinal))
            {
                error = $"{flag} needs a value";
                return false;
            }
            switch (flag)
            {
                case "--out": o.Out = Path.GetFullPath(value); break;
                case "--assets": o.Assets = value; break;
                case "--thumbs": o.Thumbs = Path.GetFullPath(value); break;
                case "--engine": o.Engine = value; break;
                case "--engine-dir": o.EngineDir = Path.GetFullPath(value); break;
                case "--aes": o.Keys.Add(value); break;
                case "--mappings": o.Mappings = Path.GetFullPath(value); break;
                case "--tool-dir": o.ToolDir = Path.GetFullPath(value); break;
                case "--nanite": o.Nanite = value; break;
                case "--threads":
                    if (!int.TryParse(value, out o.Threads) || o.Threads < 1)
                    {
                        error = "--threads needs a number of 1 or more";
                        return false;
                    }
                    break;
                default:
                    error = $"unknown option {flag}";
                    return false;
            }
        }
        if (o.Command == "export" && o.Assets == null)
        {
            error = "export needs --assets LIST (one package path per line)";
            return false;
        }
        if (o.Out == "")
        {
            error = "--out is needed";
            return false;
        }
        if (o.Nanite is not ("fallback" or "source" or "both"))
        {
            error = "--nanite takes fallback, source or both";
            return false;
        }
        return true;
    }
}

// A problem the user can fix (a missing key, a wrong path); printed without a stack.
public sealed class UserError(string message) : Exception(message);
