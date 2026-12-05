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
        if (c.GetOrDefault("bHiddenInGame", false) || !c.GetOrDefault("bVisible", true))
            return false;
        var actor = c.Outer?.Load();
        return actor == null || !actor.GetOrDefault("bHidden", false) && !actor.GetOrDefault("bIsEditorOnlyActor", false);
    }

    static FTransform LocalOf(UObject c) => new(
        c.GetOrDefault("RelativeRotation", FRotator.ZeroRotator).Quaternion(),
        c.GetOrDefault("RelativeLocation", FVector.ZeroVector),
        c.GetOrDefault("RelativeScale3D", FVector.OneVector));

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

    static void WriteProperties(Session s, Utf8JsonWriter w, UObject c, Report r)
    {
        switch (c.ExportType)
        {
            case "StaticMeshComponent" or "InstancedStaticMeshComponent" or "HierarchicalInstancedStaticMeshComponent" or "FoliageInstancedStaticMeshComponent":
            {
                w.WriteString("mesh", Asset(s, r, c.GetOrDefault<FPackageIndex?>("StaticMesh")));
                w.WriteStartArray("materials");
                foreach (var m in c.GetOrDefault<FPackageIndex[]>("OverrideMaterials", []))
                    w.WriteStringValue(Asset(s, r, m));
                w.WriteEndArray();
                w.WriteBoolean("shadows", c.GetOrDefault("CastShadow", true));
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
                var intensity = c.GetOrDefault("Intensity", directional ? 10f : local ? 5000f : 1f);
                var units = Enum(c, "IntensityUnits", "Unitless");
                w.WriteNumber("intensity", intensity);
                w.WriteString("units", units);
                var color = c.GetOrDefault("LightColor", new FColor(255, 255, 255, 255));
                w.Floats("color", color.R, color.G, color.B);
                w.WriteBoolean("use_temperature", c.GetOrDefault("bUseTemperature", false));
                w.WriteNumber("temperature", c.GetOrDefault("Temperature", 6500f));
                w.WriteBoolean("shadows", c.GetOrDefault("CastShadows", true));
                w.WriteNumber("radius", c.GetOrDefault("AttenuationRadius", 1000f));
                w.WriteBoolean("inverse_squared", c.GetOrDefault("bUseInverseSquaredFalloff", true));
                w.WriteNumber("inner_cone", c.GetOrDefault("InnerConeAngle", 0f));
                w.WriteNumber("outer_cone", c.GetOrDefault("OuterConeAngle", c.ExportType == "SpotLightComponent" ? 44f : 0f));
                w.WriteNumber("width", c.GetOrDefault("SourceWidth", 64f));
                w.WriteNumber("height", c.GetOrDefault("SourceHeight", 64f));
                w.WriteNumber("barn_angle", c.GetOrDefault("BarnDoorAngle", 88f));
                break;
            }
            case "CameraComponent" or "CineCameraComponent":
                w.WriteNumber("fov", c.GetOrDefault("FieldOfView", 90f));
                w.WriteNumber("aspect", c.GetOrDefault("AspectRatio", 1.777778f));
                w.WriteBoolean("orthographic", Enum(c, "ProjectionMode", "Perspective") == "Orthographic");
                w.WriteNumber("ortho_width", c.GetOrDefault("OrthoWidth", 512f));
                break;
            case "DecalComponent":
            {
                w.WriteString("material", Asset(s, r, c.GetOrDefault<FPackageIndex?>("DecalMaterial")));
                var size = c.GetOrDefault("DecalSize", new FVector(128, 256, 256));
                w.Floats("size", size.X, size.Y, size.Z);
                break;
            }
            case "ExponentialHeightFogComponent":
            {
                w.WriteNumber("density", c.GetOrDefault("FogDensity", 0.02f));
                w.WriteNumber("falloff", c.GetOrDefault("FogHeightFalloff", 0.2f));
                w.WriteNumber("start", c.GetOrDefault("StartDistance", 0f));
                var color = c.GetOrDefault("FogInscatteringLuminance", c.GetOrDefault("FogInscatteringColor", new FLinearColor(0.447f, 0.638f, 1f, 1f)));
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

    // An enum property's value without its type ("ELightUnits::Candelas" is Candelas).
    static string Enum(UObject c, string name, string fallback)
    {
        var v = c.GetOrDefault<FName>(name);
        if (v.IsNone || v.Text == "")
            return fallback;
        var text = v.Text;
        return text[(text.LastIndexOf(':') + 1)..];
    }

    // A component vertex's texel: each subsection keeps its edge vertices twice.
    static int Texel(int v, int sub, int subsections)
    {
        var section = Math.Min(v / sub, subsections - 1);
        return section * (sub + 1) + v - section * sub;
    }
}
