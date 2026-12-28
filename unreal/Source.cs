// Opening what the user points at: an uncooked project (or a folder of its
// content), or a cooked game's containers, as one CUE4Parse file provider.
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using CUE4Parse.Compression;
using CUE4Parse.Encryption.Aes;
using CUE4Parse.FileProvider;
using CUE4Parse.FileProvider.Objects;
using CUE4Parse.FileProvider.Vfs;
using CUE4Parse.MappingsProvider.Usmap;
using CUE4Parse.UE4.Objects.Core.Misc;
using CUE4Parse.UE4.Readers;
using CUE4Parse.UE4.Versions;

namespace Toolgun.Unreal;

public sealed class Source : IDisposable
{
    public required AbstractVfsFileProvider Provider;
    // "Unreal project", "Unreal content folder", "Cooked game (pak)", "Cooked game (IoStore)".
    public required string Kind;
    public required bool Cooked;
    public required string Engine;
    public required string Root;
    // Path prefixes (in the provider's keys) whose packages are listed; the
    // rest (the engine's content) only resolves references.
    public required List<string> Listed;
    public readonly List<string> Notes = [];
    public bool NeedsMappings;
    public readonly List<string> MissingKeys = [];

    public void Dispose() => Provider.Dispose();

    public static Source Open(Options o)
    {
        var path = o.Source;
        if (!File.Exists(path) && !Directory.Exists(path))
            throw new UserError($"{path} does not exist");
        if (o.EngineDir != null && !Directory.Exists(Path.Combine(o.EngineDir, "Content")))
            throw new UserError($"{o.EngineDir} has no Content folder: --engine-dir needs an Unreal Engine folder");
        if (o.Mappings != null && !File.Exists(o.Mappings))
            throw new UserError($"mappings file {o.Mappings} does not exist");
        InitCompression(o);
        var ext = File.Exists(path) ? Path.GetExtension(path).ToLowerInvariant() : "";
        if (ext is ".pak" or ".utoc" or ".ucas")
            return OpenCooked(o, [Path.GetDirectoryName(path)!], path);
        if (ext is ".uasset" or ".umap" or ".uproject")
            return OpenUncooked(o, Path.GetDirectoryName(path)!);
        if (Directory.Exists(path))
        {
            var paks = FindPakFolders(path);
            if (paks.Count > 0 && !HasUncooked(path))
                return OpenCooked(o, paks, null);
            return OpenUncooked(o, path);
        }
        throw new UserError($"{path} is not an Unreal project, content folder, game folder, .pak or .utoc");
    }

    static void InitCompression(Options o)
    {
        var dir = o.ToolDir ?? Path.Combine(AppContext.BaseDirectory, "cache");
        Directory.CreateDirectory(dir);
        try
        {
            OodleHelper.Initialize(Path.Combine(dir, OodleHelper.OodleFileName));
        }
        catch (Exception e)
        {
            Console.Error.WriteLine($"toolgun-unreal: no Oodle ({e.Message.Split('\n')[0]}); Oodle-compressed data will fail");
        }
        try
        {
            ZlibHelper.Initialize(Path.Combine(dir, ZlibHelper.DllName));
        }
        catch (Exception e)
        {
            Console.Error.WriteLine($"toolgun-unreal: no zlib-ng ({e.Message.Split('\n')[0]}); zlib-compressed data will fail");
        }
    }

    // ---- uncooked ---------------------------------------------------------------------------

    static bool HasUncooked(string dir)
    {
        if (Directory.EnumerateFiles(dir, "*.uproject", SearchOption.TopDirectoryOnly).Any())
            return true;
        if (Directory.Exists(Path.Combine(dir, "Content")))
            return Directory.EnumerateFiles(Path.Combine(dir, "Content"), "*.uasset", SearchOption.AllDirectories).Any();
        return Directory.EnumerateFiles(dir, "*.uasset", SearchOption.AllDirectories).Take(1).Any()
            && !Directory.EnumerateFiles(dir, "*.pak", SearchOption.AllDirectories).Any()
            && !Directory.EnumerateFiles(dir, "*.utoc", SearchOption.AllDirectories).Any();
    }

    static Source OpenUncooked(Options o, string path)
    {
        // The project: the folder holding a .uproject at or above path; else
        // the folder holding the Content folder path is in; else path itself
        // (a loose folder, mounted as a project named after it).
        string? projectRoot = null;
        for (var d = new DirectoryInfo(path); d != null; d = d.Parent)
        {
            if (d.GetFiles("*.uproject").Length > 0)
            {
                projectRoot = d.FullName;
                break;
            }
        }
        var kind = "Unreal project";
        if (projectRoot == null)
        {
            kind = "Unreal content folder";
            for (var d = new DirectoryInfo(path); d != null; d = d.Parent)
            {
                if (d.Name == "Content" && d.Parent != null)
                {
                    projectRoot = d.Parent.FullName;
                    break;
                }
            }
            if (projectRoot == null && Directory.Exists(Path.Combine(path, "Content")))
                projectRoot = path;
        }
        var mounts = new List<(string Dir, string Mount)>();
        var virtualPaths = new Dictionary<string, string>();
        var listed = new List<string>();
        string projectName;
        if (projectRoot != null)
        {
            var uproject = Directory.GetFiles(projectRoot, "*.uproject").FirstOrDefault();
            projectName = uproject != null ? Path.GetFileNameWithoutExtension(uproject) : new DirectoryInfo(projectRoot).Name;
            var content = Path.Combine(projectRoot, "Content");
            if (Directory.Exists(content))
                mounts.Add((content, projectName + "/Content/"));
            AddPlugins(Path.Combine(projectRoot, "Plugins"), projectName + "/Plugins/", mounts, virtualPaths);
            // List what the user pointed at: the whole project, or a folder in it.
            var full = Path.GetFullPath(path);
            foreach (var (dir, mount) in mounts)
            {
                if (full == projectRoot || full.StartsWith(dir + Path.DirectorySeparatorChar) || full == dir)
                    listed.Add(full.Length > dir.Length && full.StartsWith(dir) ? mount + full[(dir.Length + 1)..].Replace('\\', '/') + "/" : mount);
            }
            if (listed.Count == 0)
                listed.Add(projectName + "/");
        }
        else
        {
            projectName = new DirectoryInfo(path).Name;
            mounts.Add((path, projectName + "/Content/"));
            listed.Add(projectName + "/Content/");
        }
        // The engine's content, for /Engine/ references (materials, shapes):
        // given, else an engine the project sits in (a source build), else
        // the Epic Games Launcher's install of the version the .uproject names.
        var engineDir = o.EngineDir;
        if (engineDir == null)
        {
            for (var d = new DirectoryInfo(projectRoot ?? path); d != null && engineDir == null; d = d.Parent)
            {
                var e = Path.Combine(d.FullName, "Engine");
                if (Directory.Exists(Path.Combine(e, "Content")) && Directory.Exists(Path.Combine(e, "Source")))
                    engineDir = e;
            }
        }
        var association = EngineAssociation(projectRoot);
        engineDir ??= InstalledEngine(association);
        if (engineDir != null)
        {
            mounts.Add((Path.Combine(engineDir, "Content"), "Engine/Content/"));
            AddPlugins(Path.Combine(engineDir, "Plugins"), "Engine/Plugins/", mounts, virtualPaths);
        }

        // The packages' own version decides how CUE4Parse reads them.
        var game = o.Engine != null ? GameOf(o.Engine) : EGame.GAME_UE5_LATEST;
        var engine = o.Engine ?? "";
        if (o.Engine == null)
        {
            var first = mounts.Take(1).SelectMany(m => Directory.EnumerateFiles(m.Dir, "*.uasset", SearchOption.AllDirectories)).FirstOrDefault();
            if (first != null && ReadPackageVersion(first) is { } v)
            {
                (game, engine) = GameOfPackage(v.ue4, v.ue5);
            }
            // Packages keep the version that saved them last; the project
            // names its own (a source build's is a GUID).
            if (Version.TryParse(association, out _))
                engine = association!;
        }
        var provider = new LooseProvider(mounts, new VersionContainer(game), projectName);
        provider.Initialize();
        foreach (var (k, v) in virtualPaths)
            provider.VirtualPaths[k] = v;
        var source = new Source
        {
            Provider = provider,
            Kind = kind,
            Cooked = false,
            Engine = engine,
            Root = projectRoot ?? path,
            Listed = listed,
        };
        if (engineDir == null)
            source.Notes.Add("No Unreal Engine folder was found for this project: set the engine folder (--engine-dir) so the /Engine/ materials and meshes it uses can be read.");
        return source;
    }

    // The version a project's .uproject names in EngineAssociation ("5.4").
    static string? EngineAssociation(string? projectRoot)
    {
        var uproject = projectRoot != null ? Directory.GetFiles(projectRoot, "*.uproject").FirstOrDefault() : null;
        if (uproject != null)
        {
            try
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(uproject));
                if (doc.RootElement.TryGetProperty("EngineAssociation", out var a) && a.ValueKind == JsonValueKind.String)
                    return a.GetString();
            }
            catch (JsonException)
            {
            }
        }
        return null;
    }

    // The Engine folder of the launcher's install of a version: UE_5.4 under
    // Epic Games in Program Files (Windows) or /Users/Shared (macOS), or
    // ~/UnrealEngine (Linux, where Epic ships no launcher).
    static string? InstalledEngine(string? version)
    {
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var candidates = new List<string>();
        if (!string.IsNullOrEmpty(version))
        {
            candidates.Add(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Epic Games", "UE_" + version, "Engine"));
            candidates.Add(Path.Combine("/Users/Shared/Epic Games", "UE_" + version, "Engine"));
        }
        candidates.Add(Path.Combine(home, "UnrealEngine", "Engine"));
        return candidates.FirstOrDefault(e => Directory.Exists(Path.Combine(e, "Content")));
    }

    static void AddPlugins(string pluginsDir, string mountPrefix, List<(string, string)> mounts, Dictionary<string, string> virtualPaths)
    {
        if (!Directory.Exists(pluginsDir))
            return;
        foreach (var uplugin in Directory.EnumerateFiles(pluginsDir, "*.uplugin", SearchOption.AllDirectories))
        {
            var dir = Path.GetDirectoryName(uplugin)!;
            var content = Path.Combine(dir, "Content");
            if (!Directory.Exists(content))
                continue;
            var rel = Path.GetRelativePath(pluginsDir, dir).Replace('\\', '/');
            mounts.Add((content, mountPrefix + rel + "/Content/"));
            virtualPaths[Path.GetFileNameWithoutExtension(uplugin)] = (mountPrefix + rel).TrimEnd('/');
        }
    }

    // FileVersionUE4 and FileVersionUE5 of an uncooked package's summary.
    internal static (int ue4, int ue5)? ReadPackageVersion(string file)
    {
        try
        {
            using var f = File.OpenRead(file);
            var b = new byte[24];
            if (f.Read(b, 0, b.Length) < 24 || BitConverter.ToUInt32(b, 0) != 0x9E2A83C1)
                return null;
            var legacy = BitConverter.ToInt32(b, 4);
            var ue4 = BitConverter.ToInt32(b, 12);
            var ue5 = legacy <= -8 ? BitConverter.ToInt32(b, 16) : 0;
            return (ue4, ue5);
        }
        catch
        {
            return null;
        }
    }

    internal static (EGame, string) GameOfPackage(int ue4, int ue5)
    {
        if (ue5 == 0)
            return ue4 >= 522 ? (EGame.GAME_UE4_27, "4.27") : ue4 >= 518 ? (EGame.GAME_UE4_25, "4.25") : (EGame.GAME_UE4_LATEST, "4");
        return ue5 switch
        {
            < 1004 => (EGame.GAME_UE5_0, "5.0"),
            < 1008 => (EGame.GAME_UE5_1, "5.1"),
            < 1009 => (EGame.GAME_UE5_2, "5.2"),
            < 1010 => (EGame.GAME_UE5_3, "5.3"),
            < 1013 => (EGame.GAME_UE5_4, "5.4"),
            < 1014 => (EGame.GAME_UE5_5, "5.5"),
            < 1017 => (EGame.GAME_UE5_6, "5.6"),
            < 1018 => (EGame.GAME_UE5_7, "5.7"),
            _ => (EGame.GAME_UE5_8, "5.8"),
        };
    }

    public static EGame GameOf(string version)
    {
        var name = "GAME_UE" + version.Trim().Replace('.', '_');
        if (Enum.TryParse<EGame>(name, out var g))
            return g;
        throw new UserError($"unknown engine version '{version}': give it as 4.27, 5.0 ... 5.8");
    }

    // ---- cooked -----------------------------------------------------------------------------

    static List<string> FindPakFolders(string dir)
    {
        var found = new List<string>();
        foreach (var f in Directory.EnumerateFiles(dir, "*.*", SearchOption.AllDirectories))
        {
            var e = Path.GetExtension(f).ToLowerInvariant();
            if (e is not (".pak" or ".utoc"))
                continue;
            if (f.Contains("ThirdParty") || f.Contains("CEF3"))
                continue;
            var d = Path.GetDirectoryName(f)!;
            if (!found.Contains(d))
                found.Add(d);
        }
        // Nested Paks folders (Paks/~mods) are read by the outermost one.
        found.Sort(StringComparer.Ordinal);
        var result = new List<string>();
        foreach (var d in found)
            if (!result.Any(r => d.StartsWith(r + Path.DirectorySeparatorChar)))
                result.Add(d);
        return result;
    }

    static Source OpenCooked(Options o, List<string> pakDirs, string? onlyFile)
    {
        var gameRoot = GameRootOf(pakDirs[0]);
        string engine;
        EGame game;
        var notes = new List<string>();
        if (o.Engine != null)
        {
            game = GameOf(o.Engine);
            engine = o.Engine;
        }
        else if (DetectEngine(gameRoot) is { } v)
        {
            engine = v;
            game = GameOf(v);
        }
        else
        {
            game = EGame.GAME_UE5_LATEST;
            engine = "";
            notes.Add("The engine version was not found in the game's executable: reading as the latest UE5 (give --engine X.Y if assets fail).");
        }
        var dirs = pakDirs.Select(d => new DirectoryInfo(d)).ToArray();
        var provider = new DefaultFileProvider(dirs[0], dirs[1..], SearchOption.AllDirectories, new VersionContainer(game), StringComparer.OrdinalIgnoreCase);
        provider.Initialize();
        var mappings = o.Mappings ?? FindMappings(gameRoot);
        if (mappings != null)
        {
            provider.MappingsContainer = new FileUsmapTypeMappingsProvider(mappings);
            notes.Add($"Mappings from {mappings}.");
        }
        var keys = new List<KeyValuePair<FGuid, FAesKey>>();
        foreach (var k in o.Keys)
        {
            var colon = k.IndexOf(':');
            var guid = colon > 0 ? new FGuid(k[..colon].Replace("-", "")) : new FGuid();
            var key = colon > 0 ? k[(colon + 1)..] : k;
            if (!key.StartsWith("0x", StringComparison.OrdinalIgnoreCase))
                key = "0x" + key;
            try
            {
                keys.Add(new(guid, new FAesKey(key)));
            }
            catch (Exception)
            {
                throw new UserError("invalid AES key: give 64 hex digits, optionally after GUID:");
            }
        }
        // The empty one, for what is not encrypted, comes last: it also opens a
        // container whose files are encrypted and its list is not, and then the
        // user's key would never be tried.
        keys.Add(new(new FGuid(), new FAesKey(new byte[32])));
        // In turn: given together, two keys without a GUID (the empty one and
        // the user's) mount the same container at once, and it ends up empty
        // or listed twice.
        foreach (var (guid, key) in keys)
            provider.SubmitKey(guid, key);
        provider.PostMount();
        provider.LoadVirtualPaths();
        var ioStore = provider.MountedVfs.Any(v => v.Path.EndsWith(".utoc", StringComparison.OrdinalIgnoreCase));
        var source = new Source
        {
            Provider = provider,
            Kind = ioStore ? "Cooked game (IoStore)" : "Cooked game (pak)",
            Cooked = true,
            Engine = engine,
            Root = gameRoot,
            Listed = [""],
        };
        source.Notes.AddRange(notes);
        foreach (var guid in provider.RequiredKeys)
            source.MissingKeys.Add(guid.ToString(EGuidFormats.UniqueObjectGuid));
        if (source.MissingKeys.Count > 0)
            source.Notes.Add($"{source.MissingKeys.Count} encrypted container(s) stay locked: give their AES key with --aes GUID:0xKEY.");
        if (mappings == null && game >= EGame.GAME_UE5_0)
            source.NeedsMappings = true;
        if (onlyFile != null)
            source.Notes.Add($"Every container beside {Path.GetFileName(onlyFile)} is read too, since they share one game.");
        return source;
    }

    // The game's root: the folder above <Game>/Content/Paks.
    static string GameRootOf(string paks)
    {
        var d = new DirectoryInfo(paks);
        if (d.Name.Equals("Paks", StringComparison.OrdinalIgnoreCase) && d.Parent?.Parent?.Parent != null)
            return d.Parent.Parent.Parent.FullName;
        return d.Parent?.FullName ?? paks;
    }

    static string? FindMappings(string root)
    {
        try
        {
            return Directory.EnumerateFiles(root, "*.usmap", SearchOption.AllDirectories).FirstOrDefault();
        }
        catch
        {
            return null;
        }
    }

    // A cooked game's engine version, from the "++UE5+Release-5.3" branch name
    // its executable carries (UTF-16 in Windows builds, UTF-8 in others).
    static string? DetectEngine(string root)
    {
        var exes = new List<string>();
        try
        {
            foreach (var f in Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories))
            {
                var n = Path.GetFileName(f);
                if (f.Contains("Binaries") && !f.Contains("ThirdParty") && (n.EndsWith(".exe") || !n.Contains('.')) && new FileInfo(f).Length > 20 << 20)
                    exes.Add(f);
            }
        }
        catch
        {
            return null;
        }
        var utf16 = new Regex(@"\+\+UE([45])\+Release-(\d)\.(\d+)", RegexOptions.Compiled);
        foreach (var exe in exes.OrderByDescending(e => e.Contains("Shipping")))
        {
            using var f = File.OpenRead(exe);
            var buffer = new byte[1 << 22];
            int read;
            var carry = "";
            while ((read = f.Read(buffer, 0, buffer.Length)) > 0)
            {
                var a = carry + Encoding.Latin1.GetString(buffer, 0, read);
                var m = utf16.Match(a);
                if (!m.Success)
                    m = utf16.Match(Encoding.Unicode.GetString(buffer, 0, read & ~1));
                if (m.Success)
                    return $"{m.Groups[2].Value}.{m.Groups[3].Value}";
                carry = a.Length > 64 ? a[^64..] : a;
            }
        }
        return null;
    }
}

// Loose uncooked packages mounted where their package paths say they live:
// a project's Content at <Project>/Content/, the engine's at Engine/Content/,
// plugins at <Root>/Plugins/<...>/Content/ (and /PluginName/ through VirtualPaths).
public sealed class LooseProvider(List<(string Dir, string Mount)> mounts, VersionContainer versions, string projectName)
    : AbstractVfsFileProvider(versions, StringComparer.OrdinalIgnoreCase)
{
    public override void Initialize()
    {
        var files = new Dictionary<string, GameFile>(StringComparer.OrdinalIgnoreCase);
        var containers = new Dictionary<EGame, VersionContainer>();
        foreach (var (dir, mount) in mounts)
        {
            if (!Directory.Exists(dir))
                continue;
            var baseDir = new DirectoryInfo(dir);
            foreach (var file in baseDir.EnumerateFiles("*.*", SearchOption.AllDirectories))
            {
                var ext = file.Extension.TrimStart('.').ToUpperInvariant();
                if (!GameFile.UeKnownExtensionsSet.Contains(ext))
                    continue;
                if (file.FullName.Contains("__ExternalObjects__"))
                    continue;
                // Each package is read as the engine version that saved it: a
                // project holds packages from several (StarterContent is 5.1).
                var versions = Versions;
                if (ext is "UASSET" or "UMAP" && Source.ReadPackageVersion(file.FullName) is { } v)
                {
                    var game = Source.GameOfPackage(v.ue4, v.ue5).Item1;
                    lock (containers)
                    {
                        if (!containers.TryGetValue(game, out versions!))
                            containers[game] = versions = new VersionContainer(game);
                    }
                }
                var gf = new OsGameFile(baseDir, file, mount, versions);
                files[gf.Path] = gf;
            }
        }
        // ProjectName (what /Game/ maps to) is the root of the first key that
        // is not the engine's: every project key starts with projectName/.
        _ = projectName;
        Files.AddFiles(files);
    }
}
