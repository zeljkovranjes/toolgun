// Materials, material instances and material functions, as FModel writes
// them (Type, Name, Properties), with every object path made a package path
// (/Game/A/B.B). An editor package also carries the material's graph: its
// inputs (BaseColor, Normal, ... from the MaterialEditorOnlyData object) and
// every expression node by name, for toolgun to evaluate. The parent, the
// textures and the functions a material uses are exported with it.
using CUE4Parse.UE4.Assets;
using CUE4Parse.UE4.Assets.Exports;
using Newtonsoft.Json;
using Newtonsoft.Json.Linq;

namespace Toolgun.Unreal;

public static class Materials
{
    public static void Write(Session s, IPackage package, UObject material, Report r)
    {
        var path = Paths.Package(material.GetPathName());
        var root = Normalize(JObject.FromObject(material, JsonSerializer.Create(JsonSettings)));
        if (!s.Source.Cooked)
        {
            var graph = new JObject();
            var nodes = new JObject();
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
                if (e.ExportType == "MaterialEditorOnlyData" || e.ExportType == "MaterialFunctionEditorOnlyData")
                    graph["inputs"] = Normalize(JObject.FromObject(e, JsonSerializer.Create(JsonSettings)))["Properties"] ?? new JObject();
                else if (e.ExportType.StartsWith("MaterialExpression"))
                {
                    var node = Normalize(JObject.FromObject(e, JsonSerializer.Create(JsonSettings)));
                    nodes[e.Name] = new JObject
                    {
                        ["class"] = e.ExportType["MaterialExpression".Length..],
                        ["properties"] = node["Properties"] ?? new JObject(),
                    };
                }
            }
            // A UE4-saved material keeps its inputs on itself.
            if (graph["inputs"] == null && root["Properties"] is JObject own && own["BaseColor"] != null)
                graph["inputs"] = own;
            graph["nodes"] = nodes;
            root["Graph"] = graph;
        }
        // What it uses: its parent, textures and functions.
        foreach (var reference in References(root))
        {
            if (reference.Class.Contains("Texture") || reference.Class.StartsWith("Material") && !reference.Class.StartsWith("MaterialExpression") || reference.Class.StartsWith("MaterialFunction"))
            {
                var package2 = Paths.Package(reference.Path);
                if (package2 == path)
                    continue;
                if (!r.Uses.Contains(package2))
                    r.Uses.Add(package2);
                s.Enqueue(package2);
            }
        }
        var json = s.OutPath(path, ".mat.json");
        File.WriteAllText(json, root.ToString(Formatting.Indented));
        r.Files.Add(Path.GetRelativePath(s.Options.Out, json).Replace('\\', '/'));
    }

    static readonly JsonSerializerSettings JsonSettings = new() { ReferenceLoopHandling = ReferenceLoopHandling.Ignore };

    // Every {ObjectName, ObjectPath} reference: its class (from
    // "Class'Name'") and package path.
    static IEnumerable<(string Class, string Path)> References(JObject token)
    {
        foreach (var o in token.DescendantsAndSelf().OfType<JObject>())
        {
            if (o["ObjectName"] is JValue { Value: string name } && o["ObjectPath"] is JValue { Value: string p })
            {
                var quote = name.IndexOf('\'');
                yield return (quote > 0 ? name[..quote] : "", p);
            }
        }
    }

    // ObjectPath "UETest/Content/A/B.7" to "/Game/A/B.B" (the export index
    // CUE4Parse writes is no use outside it).
    public static JObject Normalize(JObject o)
    {
        foreach (var r in o.DescendantsAndSelf().OfType<JObject>().ToList())
        {
            if (r["ObjectPath"] is JValue { Value: string p } && r["ObjectName"] is JValue { Value: string name })
            {
                var package = Paths.Package(p);
                var quote = name.IndexOf('\'');
                var objectName = quote >= 0 ? name[(quote + 1)..].TrimEnd('\'') : name;
                var colon = objectName.LastIndexOf(':');
                if (colon >= 0)
                    objectName = objectName[(colon + 1)..];
                r["ObjectPath"] = package + "." + objectName;
            }
        }
        return o;
    }
}
