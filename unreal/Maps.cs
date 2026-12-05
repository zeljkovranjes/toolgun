// Levels (.umap): every placed component with its world transform, in the
// level's package and, for a World Partition level, in its one-file-per-actor
// packages (__ExternalActors__). What each component carries is what toolgun
// turns into s&box components: static meshes (and their instances), lights,
// cameras, decals, the sky light, height fog and landscapes.
//
// <id>.map.json:
// { "name", "path", "components": [{ "name", "class", "actor", "actor_class",
//     "position", "rotation" (quaternion), "scale",   world, Unreal's space
//     ...what the class carries }],
//   "landscapes": [{ "name", "material", "position", "rotation", "scale",
//     "size": [x verts, y verts], "heights": range (u16, row-major, 32768 = 0),
//     "layers": [{ "name", "weights": range (u8, same grid) }] }] }
//
// Properties an author left at Unreal's default are not in the package, so
// each is read with Unreal's default (LightComponent.cpp, LocalLightComponent.cpp,
// SpotLightComponent.cpp, DirectionalLightComponent.cpp, DecalComponent.cpp).
using System.Text.Json;
using CUE4Parse.UE4.Assets;
using CUE4Parse.UE4.Assets.Exports;
using CUE4Parse.UE4.Assets.Exports.Component.Landscape;
using CUE4Parse.UE4.Assets.Exports.Component.StaticMesh;
using CUE4Parse.UE4.Assets.Exports.Texture;
using CUE4Parse.UE4.Objects.Core.Math;
using CUE4Parse.UE4.Objects.UObject;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.PixelFormats;

namespace Toolgun.Unreal;

public static class Maps
{
    // Components that only draw in the editor.
    static readonly HashSet<string> EditorOnly = ["BillboardComponent", "ArrowComponent", "DrawFrustumComponent", "SplineComponent", "TextRenderComponent", "MaterialBillboardComponent", "SphereReflectionCaptureComponent", "BoxReflectionCaptureComponent", "PlaneReflectionCaptureComponent"];

    public static void Write(Session s, IPackage package, UObject world, Report r)
    {
        var path = Paths.Package(world.GetPathName());
        var packages = new List<IPackage> { package };
        foreach (var external in ExternalActors(s, path))
        {
            try
            {
                packages.Add(s.Source.Provider.LoadPackage(external));
            }
            catch (Exception e)
            {
                r.Warnings.Add($"{external}: {e.Message.Split('\n')[0]}");
            }
        }
        var components = new Dictionary<string, UObject>(StringComparer.OrdinalIgnoreCase);
        var landscapes = new Dictionary<string, List<ULandscapeComponent>>();
        foreach (var p in packages)
            foreach (var lazy in p.ExportsLazy)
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
                if (!e.ExportType.EndsWith("Component") || EditorOnly.Contains(e.ExportType))
                    continue;
                components[e.GetPathName()] = e;
                if (e is ULandscapeComponent lc && e.Outer != null)
                {
                    var key = e.Outer.GetPathName();
                    if (!landscapes.TryGetValue(key, out var list))
                        landscapes[key] = list = [];
                    list.Add(lc);
                }
            }

        var bin = s.OutPath(path, ".map.bin");
        var json = s.OutPath(path, ".map.json");
        using var blob = new Blob(bin);
        using var stream = File.Create(json);
        using var w = new Utf8JsonWriter(stream, new JsonWriterOptions { Indented = true });
        w.WriteStartObject();
        w.WriteString("name", world.Name);
        w.WriteString("path", path);
        w.WriteNumber("packages", packages.Count);
        w.WriteStartArray("components");
        var cache = new Dictionary<string, FTransform>(StringComparer.OrdinalIgnoreCase);
        foreach (var (key, c) in components)
        {
            if (c is ULandscapeComponent || !Wanted(c) || !Visible(c))
                continue;
            var t = WorldOf(c, components, cache, 0);
            w.WriteStartObject();
            w.WriteString("name", c.Name);
            w.WriteString("class", c.ExportType);
            var actor = c.Outer?.Load();
            w.WriteString("actor", actor?.GetOrDefault<string>("ActorLabel") ?? c.Outer?.Name.Text ?? "");
            w.WriteString("actor_class", actor?.ExportType ?? "");
            WriteTransform(w, t);
            WriteProperties(s, w, c, r);
            w.WriteEndObject();
        }
        w.WriteEndArray();
        w.WriteStartArray("landscapes");
        foreach (var (key, list) in landscapes)
        {
            try
            {
                WriteLandscape(s, w, blob, key, list, components, cache, r);
            }
            catch (Exception e)
            {
                r.Warnings.Add($"landscape {key}: {e.Message.Split('\n')[0]}");
            }
        }
        w.WriteEndArray();
        w.WriteEndObject();
        w.Flush();
        r.Files.Add(Path.GetRelativePath(s.Options.Out, json).Replace('\\', '/'));
        r.Files.Add(Path.GetRelativePath(s.Options.Out, bin).Replace('\\', '/'));
    }

    // A World Partition level's actor packages: /Game/__ExternalActors__/<level's folders>/....
    static IEnumerable<string> ExternalActors(Session s, string level)
    {
        var rel = level.StartsWith("/Game/") ? level["/Game/".Length..] : level.TrimStart('/');
        var marker = "/__ExternalActors__/" + rel + "/";
        foreach (var file in s.Source.Provider.Files.Keys)
            if (file.Contains(marker, StringComparison.OrdinalIgnoreCase) && file.EndsWith(".uasset", StringComparison.OrdinalIgnoreCase))
                yield return file[..^".uasset".Length];
    }

    static bool Wanted(UObject c) => c.ExportType switch
    {
        "StaticMeshComponent" or "InstancedStaticMeshComponent" or "HierarchicalInstancedStaticMeshComponent" or "FoliageInstancedStaticMeshComponent" => true,
        "PointLightComponent" or "SpotLightComponent" or "RectLightComponent" or "DirectionalLightComponent" or "SkyLightComponent" => true,
        "CameraComponent" or "CineCameraComponent" => true,
        "DecalComponent" or "ExponentialHeightFogComponent" or "SkyAtmosphereComponent" => true,
        "PlayerStartComponent" or "CapsuleComponent" when c.Outer?.Load()?.ExportType == "PlayerStart" => true,
        _ => false,
    };

    static bool Visible(UObject c)
    {
        if (Get(c, "bHiddenInGame", false) || !Get(c, "bVisible", true))
            return false;
        var actor = c.Outer?.Load();
        return actor == null || !actor.GetOrDefault("bHidden", false) && !actor.GetOrDefault("bIsEditorOnlyActor", false);
    }

    // A component's property as it has it, else as its archetype has it: a
    // component a blueprint adds keeps only what differs from the
    // blueprint's template, which keeps only what differs from its parent's.
    static T Get<T>(UObject c, string name, T fallback)
    {
        UObject? o = c;
        for (var depth = 0; o != null && depth < 16; depth++)
        {
            if (o.TryGetValue(out T v, name))
                return v;
            o = Archetype(o);
        }
        return fallback;
    }

    // A component's template. One a blueprint's construction script adds
    // names none; its class (or a parent class) keeps it as <name>_GEN_VARIABLE,
    // or (blueprints saved by older engines) as the template of the
    // SimpleConstructionScript node whose variable has its name. One an
    // AddComponent node of the construction script makes is named after the
    // node's template (NODE_AddDecalComponent-0) with a number added (_3).
    static readonly System.Collections.Concurrent.ConcurrentDictionary<string, UObject?> Archetypes = new();

    static UObject? Archetype(UObject o) => Archetypes.GetOrAdd(o.GetPathName(), _ => FindArchetype(o));

    static UObject? FindArchetype(UObject o)
    {
        if (o.Template?.Load() is { } template)
            return template;
        if (o.Name.EndsWith("_GEN_VARIABLE"))
            return null;
        var added = Props.Enum(o, "CreationMethod", "") == "UserConstructionScript" ? PlainName(o.Name) : null;
        var cls = o.Outer?.Load()?.Class?.Load() as UStruct;
        for (var depth = 0; cls != null && depth < 16; depth++)
        {
            if (cls.Owner?.GetExportOrNull(o.Name + "_GEN_VARIABLE", StringComparison.OrdinalIgnoreCase) is { } found)
                return found;
            if (added != null && cls.Owner?.GetExportOrNull(added, StringComparison.OrdinalIgnoreCase) is { } node && node.Outer?.Name.Text == cls.Name)
                return node;
            if (cls.Owner is { } owner)
            {
                foreach (var e in owner.GetExports())
                {
                    if (e.ExportType == "SCS_Node" && e.TryGetValue(out FName variable, "VariableName") && variable.Text.Equals(o.Name, StringComparison.OrdinalIgnoreCase)
                        && e.TryGetValue(out FPackageIndex scsTemplate, "ComponentTemplate") && scsTemplate.ResolvedObject?.Load() is { } scs)
                        return scs;
                }
            }
            cls = cls.SuperStruct is { IsNull: false } super ? super.ResolvedObject?.Load() as UStruct : null;
        }
        return null;
    }

    // A name without the number Unreal appends to make it unique (Decal_3 is
    // Decal; Decal_03 and Decal_0x keep theirs, as FName does).
    static string PlainName(string name)
    {
        var under = name.LastIndexOf('_');
        if (under <= 0 || under == name.Length - 1)
            return name;
        var digits = name[(under + 1)..];
        if (!digits.All(char.IsAsciiDigit) || digits.Length > 1 && digits[0] == '0')
            return name;
        return name[..under];
    }

    static string Enum(UObject c, string name, string fallback) => Props.Enum(Get(c, name, default(FName)), fallback);

    static FTransform LocalOf(UObject c) => new(
        Get(c, "RelativeRotation", FRotator.ZeroRotator).Quaternion(),
        Get(c, "RelativeLocation", FVector.ZeroVector),
        Get(c, "RelativeScale3D", FVector.OneVector));

    static FTransform WorldOf(UObject c, Dictionary<string, UObject> components, Dictionary<string, FTransform> cache, int depth)
    {
        var key = c.GetPathName();
        if (cache.TryGetValue(key, out var known))
            return known;
        var local = LocalOf(c);
        var parent = c.GetOrDefault<FPackageIndex?>("AttachParent");
        var world = local;
        if (depth < 64 && parent is { IsNull: false } && parent.ResolvedObject is { } resolved)
        {
            var parentPath = resolved.GetPathName();
            if (components.TryGetValue(parentPath, out var p) || (resolved.TryLoad(out var loaded) && (p = loaded) != null))
                world = local * WorldOf(p, components, cache, depth + 1);
        }
        cache[key] = world;
        return world;
    }

    static void WriteTransform(Utf8JsonWriter w, FTransform t)
    {
        w.Floats("position", t.Translation.X, t.Translation.Y, t.Translation.Z);
        w.Floats("rotation", t.Rotation.X, t.Rotation.Y, t.Rotation.Z, t.Rotation.W);
        w.Floats("scale", t.Scale3D.X, t.Scale3D.Y, t.Scale3D.Z);
    }

    static string? Asset(Session s, Report r, FPackageIndex? index)
    {
        var path = Meshes.PathOf(index);
        if (path == null)
            return null;
        r.Uses.Add(path);
        s.Enqueue(path);
        return path;
    }

    // A material slot's material. A construction script's dynamic instance
    // (MaterialInstanceDynamic, kept inside the level) is no asset of its
    // own: its parent is used, without the values the script set on it.
    static string? MaterialAsset(Session s, Report r, FPackageIndex? index, UObject c)
    {
        if (index is { IsNull: false } && index.ResolvedObject is { } resolved && resolved.Class?.Name.Text == "MaterialInstanceDynamic"
            && resolved.TryLoad(out var mid))
        {
            var parent = mid.GetOrDefault<FPackageIndex?>("Parent");
            var note = $"dynamic material instances of {parent?.Name} (made by a construction script) are taken as {parent?.Name}, without the values the script set";
            lock (r.Warnings)
                if (!r.Warnings.Contains(note))
                    r.Warnings.Add(note);
            return Asset(s, r, parent);
        }
        return Asset(s, r, index);
    }

    static void WriteProperties(Session s, Utf8JsonWriter w, UObject c, Report r)
    {
        switch (c.ExportType)
        {
            case "StaticMeshComponent" or "InstancedStaticMeshComponent" or "HierarchicalInstancedStaticMeshComponent" or "FoliageInstancedStaticMeshComponent":
            {
                w.WriteString("mesh", Asset(s, r, Get<FPackageIndex?>(c, "StaticMesh", null)));
                w.WriteStartArray("materials");
                foreach (var m in Get(c, "OverrideMaterials", Array.Empty<FPackageIndex>()))
                    w.WriteStringValue(MaterialAsset(s, r, m, c));
                w.WriteEndArray();
                w.WriteBoolean("shadows", Get(c, "CastShadow", true));
                if (c is UInstancedStaticMeshComponent ism)
                {
                    w.WriteStartArray("instances");
                    foreach (var i in ism.PerInstanceSMData ?? [])
                    {
                        w.WriteStartObject();
                        WriteTransform(w, i.TransformData);
                        w.WriteEndObject();
                    }
                    w.WriteEndArray();
                }
                break;
            }
            case "PointLightComponent" or "SpotLightComponent" or "RectLightComponent" or "DirectionalLightComponent" or "SkyLightComponent":
            {
                var directional = c.ExportType == "DirectionalLightComponent";
                var local = !directional && c.ExportType != "SkyLightComponent";
                var intensity = Get(c, "Intensity", directional ? 10f : local ? 5000f : 1f);
                var units = Enum(c, "IntensityUnits", "Unitless");
                w.WriteNumber("intensity", intensity);
                w.WriteString("units", units);
                var color = Get(c, "LightColor", new FColor(255, 255, 255, 255));
                w.Floats("color", color.R, color.G, color.B);
                w.WriteBoolean("use_temperature", Get(c, "bUseTemperature", false));
                w.WriteNumber("temperature", Get(c, "Temperature", 6500f));
                w.WriteBoolean("shadows", Get(c, "CastShadows", true));
                w.WriteNumber("radius", Get(c, "AttenuationRadius", 1000f));
                w.WriteBoolean("inverse_squared", Get(c, "bUseInverseSquaredFalloff", true));
                w.WriteNumber("inner_cone", Get(c, "InnerConeAngle", 0f));
                w.WriteNumber("outer_cone", Get(c, "OuterConeAngle", c.ExportType == "SpotLightComponent" ? 44f : 0f));
                w.WriteNumber("width", Get(c, "SourceWidth", 64f));
                w.WriteNumber("height", Get(c, "SourceHeight", 64f));
                w.WriteNumber("barn_angle", Get(c, "BarnDoorAngle", 88f));
                break;
            }
            case "CameraComponent" or "CineCameraComponent":
                w.WriteNumber("fov", Get(c, "FieldOfView", 90f));
                w.WriteNumber("aspect", Get(c, "AspectRatio", 1.777778f));
                w.WriteBoolean("orthographic", Enum(c, "ProjectionMode", "Perspective") == "Orthographic");
                w.WriteNumber("ortho_width", Get(c, "OrthoWidth", 512f));
                break;
            case "DecalComponent":
            {
                w.WriteString("material", MaterialAsset(s, r, Get<FPackageIndex?>(c, "DecalMaterial", null), c));
                var size = Get(c, "DecalSize", new FVector(128, 256, 256));
                w.Floats("size", size.X, size.Y, size.Z);
                break;
            }
            case "ExponentialHeightFogComponent":
            {
                w.WriteNumber("density", Get(c, "FogDensity", 0.02f));
                w.WriteNumber("falloff", Get(c, "FogHeightFalloff", 0.2f));
                w.WriteNumber("start", Get(c, "StartDistance", 0f));
                var color = Get(c, "FogInscatteringLuminance", Get(c, "FogInscatteringColor", new FLinearColor(0.447f, 0.638f, 1f, 1f)));
                w.Floats("color", color.R, color.G, color.B);
                break;
            }
        }
    }

    // A landscape proxy's components stitched into one grid of vertices:
    // heights from each component's heightmap (R high byte, G low byte),
    // layers from its weightmaps' channels.
    static void WriteLandscape(Session s, Utf8JsonWriter w, Blob blob, string key, List<ULandscapeComponent> list, Dictionary<string, UObject> components, Dictionary<string, FTransform> cache, Report r)
    {
        int minX = int.MaxValue, minY = int.MaxValue, maxX = int.MinValue, maxY = int.MinValue;
        foreach (var c in list)
        {
            minX = Math.Min(minX, c.SectionBaseX);
            minY = Math.Min(minY, c.SectionBaseY);
            maxX = Math.Max(maxX, c.SectionBaseX + c.ComponentSizeQuads);
            maxY = Math.Max(maxY, c.SectionBaseY + c.ComponentSizeQuads);
        }
        int width = maxX - minX + 1, height = maxY - minY + 1;
        var heights = new ushort[width * height];
        Array.Fill(heights, (ushort) 32768);
        var layers = new Dictionary<string, byte[]>();
        var images = new Dictionary<string, Image<Rgba32>>();
        Image<Rgba32> Pixels(UTexture2D t)
        {
            var k = t.GetPathName();
            if (!images.TryGetValue(k, out var img))
                images[k] = img = Textures.Pixels(s, t);
            return img;
        }
        try
        {
            foreach (var c in list)
            {
                var hm = c.GetOrDefault<FPackageIndex?>("HeightmapTexture");
                if (hm == null || !hm.TryLoad<UTexture2D>(out var heightmap))
                    continue;
                var img = Pixels(heightmap);
                var ox = (int) Math.Round(img.Width * c.HeightmapScaleBias.Z);
                var oy = (int) Math.Round(img.Height * c.HeightmapScaleBias.W);
                var sub = c.SubsectionSizeQuads;
                for (var y = 0; y <= c.ComponentSizeQuads; y++)
                    for (var x = 0; x <= c.ComponentSizeQuads; x++)
                    {
                        var p = img[ox + Texel(x, sub, c.NumSubsections), oy + Texel(y, sub, c.NumSubsections)];
                        heights[(c.SectionBaseY - minY + y) * width + c.SectionBaseX - minX + x] = (ushort) (p.R << 8 | p.G);
                    }
                var textures = c.WeightmapTextures.Value;
                foreach (var a in c.WeightmapLayerAllocations)
                {
                    if (a.WeightmapTextureIndex >= textures.Length || a.LayerInfo.IsNull)
                        continue;
                    var name = a.LayerInfo.TryLoad<UObject>(out var info) ? info.GetOrDefault("LayerName", new FName(a.LayerInfo.Name)).Text : a.LayerInfo.Name;
                    if (!layers.TryGetValue(name, out var weights))
                        layers[name] = weights = new byte[width * height];
                    var wimg = Pixels(textures[a.WeightmapTextureIndex]);
                    var wx = (int) Math.Round(wimg.Width * c.WeightmapScaleBias.Z);
                    var wy = (int) Math.Round(wimg.Height * c.WeightmapScaleBias.W);
                    for (var y = 0; y <= c.ComponentSizeQuads; y++)
                        for (var x = 0; x <= c.ComponentSizeQuads; x++)
                        {
                            var p = wimg[wx + Texel(x, sub, c.NumSubsections), wy + Texel(y, sub, c.NumSubsections)];
                            weights[(c.SectionBaseY - minY + y) * width + c.SectionBaseX - minX + x] = a.WeightmapTextureChannel switch { 0 => p.R, 1 => p.G, 2 => p.B, _ => p.A };
                        }
                }
            }
        }
        finally
        {
            foreach (var img in images.Values)
                img.Dispose();
        }
        // The proxy's own transform: its root component's.
        var first = list[0];
        var proxy = first.Outer?.Load();
        var root = proxy?.GetOrDefault<FPackageIndex?>("RootComponent");
        var transform = root is { IsNull: false } && root.ResolvedObject != null && components.TryGetValue(root.ResolvedObject.GetPathName(), out var rc)
            ? WorldOf(rc, components, cache, 0)
            : FTransform.Identity;
        w.WriteStartObject();
        w.WriteString("name", proxy?.GetOrDefault<string>("ActorLabel") ?? first.Outer?.Name.Text ?? "Landscape");
        w.WriteString("material", Asset(s, r, proxy?.GetOrDefault<FPackageIndex?>("LandscapeMaterial")));
        WriteTransform(w, transform);
        w.WriteNumber("origin_x", minX);
        w.WriteNumber("origin_y", minY);
        w.WriteStartArray("size");
        w.WriteNumberValue(width);
        w.WriteNumberValue(height);
        w.WriteEndArray();
        w.Range("heights", blob.Add<ushort>(heights));
        w.WriteStartArray("layers");
        foreach (var (name, weights) in layers)
        {
            w.WriteStartObject();
            w.WriteString("name", name);
            w.Range("weights", blob.Add<byte>(weights));
            w.WriteEndObject();
        }
        w.WriteEndArray();
        w.WriteEndObject();
    }

    // A component vertex's texel: each subsection keeps its edge vertices twice.
    static int Texel(int v, int sub, int subsections)
    {
        var section = Math.Min(v / sub, subsections - 1);
        return section * (sub + 1) + v - section * sub;
    }
}
