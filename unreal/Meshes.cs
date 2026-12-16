// Static and skeletal meshes. A cooked mesh comes from its render data
// (through CUE4Parse-Conversion; a Nanite mesh's full detail from its
// clusters), an uncooked static mesh from the editor's mesh descriptions, an
// uncooked skeletal mesh from its imported LOD models.
using System.Text.Json;
using CUE4Parse.UE4.Assets.Exports;
using CUE4Parse.UE4.Assets.Exports.SkeletalMesh;
using CUE4Parse.UE4.Assets.Exports.StaticMesh;
using CUE4Parse.UE4.Objects.Core.Math;
using CUE4Parse.UE4.Objects.Engine;
using CUE4Parse.UE4.Objects.PhysicsEngine;
using CUE4Parse.UE4.Objects.UObject;
using CUE4Parse.UE4.Assets.Objects;
using CUE4Parse_Conversion.Dto;
using CUE4Parse_Conversion.Options;

namespace Toolgun.Unreal;

public sealed class LodData
{
    public float ScreenSize;
    public int Count;
    public float[] Position = [];   // xyz
    public float[] Normal = [];     // xyz
    public float[] Tangent = [];    // xyz and the binormal's sign
    public readonly List<float[]> Uvs = [];
    public byte[]? Colors;          // RGBA, sRGB
    public ushort[]? Joints;        // 8 per vertex, strongest first
    public float[]? Weights;        // 8 per vertex
    public uint[] Indices = [];
    public readonly List<(int Material, int First, int Count)> Sections = []; // first triangle, triangles
}

public sealed class BoneData
{
    public required string Name;
    public int Parent;
    public FVector Position;
    public FQuat Rotation;
    public FVector Scale;
}

public sealed class MeshData
{
    public string Kind = "static";
    public string Geometry = "render";
    public readonly List<LodData> Lods = [];
    public readonly List<(string Slot, string? Material)> Materials = [];
    public readonly List<BoneData> Bones = [];
    public readonly List<(string Name, string Bone, FVector Position, FRotator Rotation, FVector Scale)> Sockets = [];
    public readonly List<(int Lod, float Percent, float ScreenSize)> Reductions = [];
    public FKAggregateGeom? Collision;
    public bool NaniteEnabled;
    public float NaniteFallbackPercent = 100;
    public float NaniteFallbackError;
    public int SourceTriangles;
    public string? Skeleton;
    public string? PhysicsAsset;
    public UPhysicsAsset? Physics;
}

public static class Meshes
{
    const int MaxInfluences = 8;

    public static void WriteStatic(Session s, UStaticMesh sm, Report r)
    {
        var m = new MeshData();
        var materials = StaticMaterialsOf(sm);
        if (sm.RenderData is { LODs.Length: > 0 })
            FromRenderData(s, sm, m, r);
        else
            FromDescriptions(s, sm, materials, m, r);
        foreach (var mat in materials)
        {
            var slot = mat.ImportedMaterialSlotName?.Text ?? mat.MaterialSlotName?.Text ?? "";
            var path = PathOf(mat.MaterialInterface);
            if (m.Materials.Count < materials.Length)
                m.Materials.Add((slot, path));
            if (path != null)
            {
                r.Uses.Add(path);
                s.Enqueue(path);
            }
        }
        if (sm.BodySetup is { IsNull: false } && sm.BodySetup.TryLoad<UBodySetup>(out var body))
            m.Collision = body.AggGeom;
        foreach (var socket in sm.Sockets ?? [])
            if (socket.TryLoad<UStaticMeshSocket>(out var so))
                m.Sockets.Add((so.SocketName.Text, "", so.RelativeLocation, so.RelativeRotation, so.RelativeScale));
        Write(s, sm, m, r);
    }

    // An editor package keeps StaticMaterials as a tagged property; a cooked
    // one serializes it after the render data.
    static FStaticMaterial[] StaticMaterialsOf(UStaticMesh sm) =>
        sm.StaticMaterials.Length > 0 ? sm.StaticMaterials : sm.GetOrDefault<FStaticMaterial[]>("StaticMaterials", []);

    public static string? PathOf(FPackageIndex? index)
    {
        if (index == null || index.IsNull)
            return null;
        var resolved = index.ResolvedObject;
        if (resolved == null)
            return null;
        return Paths.Package(resolved.GetPathName());
    }

    // ---- cooked -------------------------------------------------------------------------------

    static void FromRenderData(Session s, UStaticMesh sm, MeshData m, Report r)
    {
        var nanite = sm.RenderData!.NaniteResources is { PageStreamingStates.Length: > 0 };
        m.NaniteEnabled = nanite;
        var format = nanite && s.Options.Nanite != "fallback" ? ENaniteMeshFormat.NaniteFirst : ENaniteMeshFormat.NoNanite;
        var dto = new StaticMeshDto(sm, new ExportOptions(meshQuality: EMeshQuality.All, naniteMeshFormat: format));
        m.Geometry = format == ENaniteMeshFormat.NaniteFirst ? "nanite" : "render";
        foreach (var lod in dto.LODs)
            m.Lods.Add(FromDto(lod, lod.IsNanite ? 1 : lod.ScreenSize));
        if (nanite && format == ENaniteMeshFormat.NoNanite)
            r.Warnings.Add("Nanite mesh: its fallback mesh was taken (--nanite source takes the full detail)");
        foreach (var mat in dto.Materials)
            m.Materials.Add((mat.SlotName, PathOf(mat.Material)));
    }

    static LodData FromDto<TVertex>(MeshLodDto<TVertex> lod, float screenSize) where TVertex : struct, IMeshVertex
    {
        var n = lod.Vertices.Length;
        var d = new LodData
        {
            ScreenSize = screenSize,
            Count = n,
            Position = new float[n * 3],
            Normal = new float[n * 3],
            Tangent = new float[n * 4],
            Indices = lod.Indices,
        };
        var uv0 = new float[n * 2];
        var skinned = typeof(TVertex) == typeof(SkinnedMeshVertex);
        if (skinned)
        {
            d.Joints = new ushort[n * MaxInfluences];
            d.Weights = new float[n * MaxInfluences];
        }
        for (var i = 0; i < n; i++)
        {
            var v = lod.Vertices[i];
            d.Position[i * 3] = v.Position.X;
            d.Position[i * 3 + 1] = v.Position.Y;
            d.Position[i * 3 + 2] = v.Position.Z;
            d.Normal[i * 3] = v.Normal.X;
            d.Normal[i * 3 + 1] = v.Normal.Y;
            d.Normal[i * 3 + 2] = v.Normal.Z;
            d.Tangent[i * 4] = v.Tangent.X;
            d.Tangent[i * 4 + 1] = v.Tangent.Y;
            d.Tangent[i * 4 + 2] = v.Tangent.Z;
            d.Tangent[i * 4 + 3] = v.Normal.W < 0 ? -1 : 1;
            uv0[i * 2] = v.Uv.U;
            uv0[i * 2 + 1] = v.Uv.V;
            if (skinned && v is SkinnedMeshVertex sv)
                PutInfluences(d, i, sv.Influences.Select(x => (x.Bone, x.Weight)));
        }
        d.Uvs.Add(uv0);
        foreach (var extra in lod.ExtraUvs)
        {
            var uv = new float[n * 2];
            for (var i = 0; i < n && i < extra.Length; i++)
            {
                uv[i * 2] = extra[i].U;
                uv[i * 2 + 1] = extra[i].V;
            }
            d.Uvs.Add(uv);
        }
        if (lod.VertexColors is { Length: > 0 } colors && colors[0].Colors.Length == n)
        {
            d.Colors = new byte[n * 4];
            for (var i = 0; i < n; i++)
            {
                var c = colors[0].Colors[i];
                d.Colors[i * 4] = c.R;
                d.Colors[i * 4 + 1] = c.G;
                d.Colors[i * 4 + 2] = c.B;
                d.Colors[i * 4 + 3] = c.A;
            }
        }
        foreach (var section in lod.Sections)
            d.Sections.Add((section.MaterialIndex, section.FirstIndex / 3, section.NumFaces));
        return d;
    }

    static void PutInfluences(LodData d, int vertex, IEnumerable<(ushort Bone, float Weight)> influences)
    {
        var top = influences.Where(x => x.Weight > 0).OrderByDescending(x => x.Weight).Take(MaxInfluences).ToArray();
        var sum = top.Sum(x => x.Weight);
        for (var k = 0; k < top.Length; k++)
        {
            d.Joints![vertex * MaxInfluences + k] = top[k].Bone;
            d.Weights![vertex * MaxInfluences + k] = sum > 0 ? top[k].Weight / sum : 0;
        }
    }

    // ---- uncooked static meshes ---------------------------------------------------------------

    static void FromDescriptions(Session s, UStaticMesh sm, FStaticMaterial[] materials, MeshData m, Report r)
    {
        if (s.Source.Cooked)
            throw new InvalidOperationException("the cooked mesh has no render data");
        m.Geometry = "description";
        var nanite = sm.GetOrDefault<FStructFallback?>("NaniteSettings");
        if (nanite != null)
        {
            m.NaniteEnabled = nanite.GetOrDefault<bool>("bEnabled");
            m.NaniteFallbackPercent = 100 * nanite.GetOrDefault("FallbackPercentTriangles", nanite.GetOrDefault("KeepPercentTriangles", 1f));
            m.NaniteFallbackError = nanite.GetOrDefault("FallbackRelativeError", 1f);
        }
        var models = sm.GetOrDefault<FStructFallback[]>("SourceModels", []);
        var hires = sm.GetOrDefault<FStructFallback?>("HiResSourceModel");
        for (var i = 0; i < models.Length; i++)
        {
            var model = models[i];
            var screen = ScreenSizeOf(model, i);
            var source = model;
            // Nanite's high-resolution source, kept apart from LOD 0 since 5.1,
            // is the full detail; LOD 0 is then the mesh Nanite falls back to.
            if (i == 0 && hires != null && s.Options.Nanite != "fallback" && BulkOf(hires) != null)
            {
                source = hires;
                m.Geometry = "description-hires";
            }
            var bulk = BulkOf(source);
            if (bulk == null)
            {
                Trace.Log($"{sm.Name} LOD {i}: no bulk data object ({source.GetOrDefault<FPackageIndex?>("StaticMeshDescriptionBulkData")?.Name})");
                var reduction = model.GetOrDefault<FStructFallback?>("ReductionSettings");
                var percent = reduction?.GetOrDefault("PercentTriangles", 1f) ?? 1f;
                if (i > 0)
                    m.Reductions.Add((i, percent * 100, screen));
                continue;
            }
            var payload = bulk.BulkData?.Payload;
            if (bulk.Owner is CUE4Parse.UE4.Assets.Package pk)
                Trace.Log($"trailer: {(pk.Trailer == null ? "none" : $"version {pk.Trailer.Header.Version} entries {pk.Trailer.Header.PayloadLookupTable?.Length} first {pk.Trailer.Header.PayloadLookupTable?.FirstOrDefault().Identifier} mode {pk.Trailer.Header.PayloadLookupTable?.FirstOrDefault().AccessMode} off {pk.Trailer.Header.PayloadLookupTable?.FirstOrDefault().OffsetInFile} payloads {pk.Trailer.Header.PayloadsDataLength} at {pk.Trailer.Header.TrailerPositionInFile} want {bulk.BulkData?.PayloadContentId} payloadToc {pk.Summary.PayloadTocOffset}")}");
            Trace.Log($"{sm.Name} LOD {i}: bulk flags {bulk.BulkData?.Flags} size {bulk.BulkData?.PayloadSize} offset {bulk.BulkData?.OffsetInFile} payload {payload?.Header.Method} raw {payload?.Header.TotalRawSize} data {payload?.Data.Length}");
            if (payload == null || payload.Data.Length == 0 && payload.Header.TotalRawSize == 0)
            {
                if (bulk.BulkData != null && bulk.BulkData.Flags.HasFlag(EFlags.IsVirtualized))
                    throw new UserError("the mesh's source is virtualized (kept on a server, not in the package)");
                continue;
            }
            var description = MeshDescriptionData.Read(CompressedBuffer.Decompress(payload));
            var build = source.GetOrDefault<FStructFallback?>("BuildSettings");
            var scale = build?.GetOrDefault("BuildScale3D", FVector.OneVector) ?? FVector.OneVector;
            var lod = BuildLod(description, materials, scale);
            lod.ScreenSize = screen;
            m.Lods.Add(lod);
            if (i == 0)
                m.SourceTriangles = lod.Indices.Length / 3;
        }
        if (m.Lods.Count == 0)
            throw new UserError("the mesh has no source geometry in its package");
        if (m.NaniteEnabled && s.Options.Nanite == "fallback" && m.NaniteFallbackPercent < 100)
            r.Warnings.Add($"Nanite mesh: toolgun reduces its source to the fallback ({m.NaniteFallbackPercent:0.#}% of the triangles)");
    }

    static float ScreenSizeOf(FStructFallback model, int lod)
    {
        var screen = model.GetOrDefault<FStructFallback?>("ScreenSize");
        if (screen != null)
            return screen.GetOrDefault("Default", lod == 0 ? 1f : 0f);
        return model.GetOrDefault("ScreenSize", lod == 0 ? 1f : 0f);
    }

    static UMeshDescriptionBulkData? BulkOf(FStructFallback model)
    {
        var index = model.GetOrDefault<FPackageIndex?>("StaticMeshDescriptionBulkData");
        if (index == null || index.IsNull)
            return null;
        return index.TryLoad<UMeshDescriptionBulkData>(out var bulk) ? bulk : null;
    }

    static float[] Floats(MeshAttribute? a, int channel = 0) => a != null && channel < a.Channels.Count && a.Channels[channel] is float[] f ? f : [];
    static int[] Ints(MeshAttribute? a) => a != null && a.Channels.Count > 0 && a.Channels[0] is int[] f ? f : [];

    static LodData BuildLod(MeshDescriptionData md, FStaticMaterial[] materials, FVector scale)
    {
        var vertices = md.Get("Vertices") ?? throw new InvalidDataException("the mesh description has no vertices");
        var instances = md.Get("VertexInstances") ?? throw new InvalidDataException("the mesh description has no vertex instances");
        var triangles = md.Get("Triangles") ?? throw new InvalidDataException("the mesh description has no triangles");
        var groups = md.Get("PolygonGroups");
        var position = Floats(vertices.Find("Position ", "Position"));
        var vertexOf = Ints(instances.Find("VertexIndex"));
        var normals = Floats(instances.Find("Normal"));
        var tangents = Floats(instances.Find("Tangent"));
        var signs = Floats(instances.Find("BinormalSign"));
        var colorAttr = instances.Find("Color");
        var colors = Floats(colorAttr);
        var uvAttr = instances.Find("TextureCoordinate");
        var corners = Ints(triangles.Find("VertexInstanceIndex"));
        var triGroup = Ints(triangles.Find("PolygonGroupIndex"));

        // Polygon groups to material slots, by imported slot name.
        var groupMaterial = new int[groups?.Count ?? 0];
        if (groups != null)
        {
            var names = groups.Find("ImportedMaterialSlotName")?.Channels.FirstOrDefault() as string[] ?? [];
            var next = 0;
            for (var g = 0; g < groupMaterial.Length; g++)
            {
                var slot = -1;
                if (g < names.Length)
                    for (var k = 0; k < materials.Length; k++)
                        if (string.Equals(materials[k].ImportedMaterialSlotName?.Text, names[g], StringComparison.OrdinalIgnoreCase))
                        {
                            slot = k;
                            break;
                        }
                groupMaterial[g] = slot >= 0 ? slot : (groups.Valid[g] ? next : 0);
                if (groups.Valid[g])
                    next++;
            }
        }

        // One output vertex per distinct vertex instance (the editor keeps one
        // per triangle corner; the build welds equal ones), triangles by material.
        var remap = new int[instances.Count];
        Array.Fill(remap, -1);
        // The key of a vertex instance: its vertex and quantized normal,
        // binormal sign, colour and every UV channel (hashed together).
        var uvSets = Enumerable.Range(0, uvAttr?.Channels.Count ?? 0).Select(c => Floats(uvAttr, c)).ToArray();
        var welded = new Dictionary<(int, int, int, int, int, int), int>();
        (int, int, int, int, int, int) Key(int vi)
        {
            static int Q(float[] a, int i, float scale) => i < a.Length ? (int) MathF.Round(a[i] * scale) : 0;
            var rest = new HashCode();
            foreach (var uv in uvSets)
            {
                rest.Add(Q(uv, vi * 2, 1e5f));
                rest.Add(Q(uv, vi * 2 + 1, 1e5f));
            }
            for (var k = 0; k < 4; k++)
                rest.Add(Q(colors, vi * 4 + k, 255));
            rest.Add(Q(signs, vi, 1));
            return (vi < vertexOf.Length ? vertexOf[vi] : 0, Q(normals, vi * 3, 1e4f), Q(normals, vi * 3 + 1, 1e4f), Q(normals, vi * 3 + 2, 1e4f),
                uvSets.Length > 0 ? Q(uvSets[0], vi * 2, 1e5f) : 0, rest.ToHashCode());
        }
        var byMaterial = new SortedDictionary<int, List<int>>();
        for (var t = 0; t < triangles.Count; t++)
        {
            if (!triangles.Valid[t])
                continue;
            var g = t < triGroup.Length ? triGroup[t] : 0;
            var mat = g >= 0 && g < groupMaterial.Length ? groupMaterial[g] : 0;
            if (!byMaterial.TryGetValue(mat, out var list))
                byMaterial[mat] = list = [];
            list.Add(t);
        }
        var order = new List<int>(instances.Count);
        var indices = new List<uint>(triangles.Count * 3);
        var d = new LodData();
        foreach (var (mat, tris) in byMaterial)
        {
            var first = indices.Count / 3;
            foreach (var t in tris)
            {
                for (var c = 0; c < 3; c++)
                {
                    var vi = corners[t * 3 + c];
                    if (remap[vi] < 0)
                    {
                        var key = Key(vi);
                        if (welded.TryGetValue(key, out var same))
                            remap[vi] = same;
                        else
                        {
                            remap[vi] = welded[key] = order.Count;
                            order.Add(vi);
                        }
                    }
                    indices.Add((uint) remap[vi]);
                }
            }
            d.Sections.Add((mat, first, tris.Count));
        }
        var n = order.Count;
        d.Count = n;
        d.Indices = indices.ToArray();
        d.Position = new float[n * 3];
        d.Normal = new float[n * 3];
        d.Tangent = new float[n * 4];
        var uvChannels = uvAttr?.Channels.Count ?? 0;
        for (var c = 0; c < Math.Max(1, uvChannels); c++)
            d.Uvs.Add(new float[n * 2]);
        if (colors.Length > 0)
            d.Colors = new byte[n * 4];
        var missingNormals = false;
        for (var o = 0; o < n; o++)
        {
            var vi = order[o];
            var v = vi < vertexOf.Length ? vertexOf[vi] : 0;
            d.Position[o * 3] = position[v * 3] * scale.X;
            d.Position[o * 3 + 1] = position[v * 3 + 1] * scale.Y;
            d.Position[o * 3 + 2] = position[v * 3 + 2] * scale.Z;
            if (normals.Length > vi * 3 + 2)
            {
                d.Normal[o * 3] = normals[vi * 3];
                d.Normal[o * 3 + 1] = normals[vi * 3 + 1];
                d.Normal[o * 3 + 2] = normals[vi * 3 + 2];
            }
            if (d.Normal[o * 3] == 0 && d.Normal[o * 3 + 1] == 0 && d.Normal[o * 3 + 2] == 0)
                missingNormals = true;
            if (tangents.Length > vi * 3 + 2)
            {
                d.Tangent[o * 4] = tangents[vi * 3];
                d.Tangent[o * 4 + 1] = tangents[vi * 3 + 1];
                d.Tangent[o * 4 + 2] = tangents[vi * 3 + 2];
            }
            d.Tangent[o * 4 + 3] = vi < signs.Length && signs[vi] < 0 ? -1 : 1;
            for (var c = 0; c < uvChannels; c++)
            {
                var uv = Floats(uvAttr, c);
                if (uv.Length > vi * 2 + 1)
                {
                    d.Uvs[c][o * 2] = uv[vi * 2];
                    d.Uvs[c][o * 2 + 1] = uv[vi * 2 + 1];
                }
            }
            if (d.Colors != null && colors.Length > vi * 4 + 3)
                for (var k = 0; k < 4; k++)
                {
                    var linear = Math.Clamp(colors[vi * 4 + k], 0, 1);
                    var srgb = k == 3 ? linear : linear <= 0.0031308f ? linear * 12.92f : 1.055f * MathF.Pow(linear, 1 / 2.4f) - 0.055f;
                    d.Colors[o * 4 + k] = (byte) MathF.Round(srgb * 255);
                }
        }
        if (missingNormals)
            SmoothNormals(d);
        if (scale.X * scale.Y * scale.Z < 0)
        {
            for (var t = 0; t < d.Indices.Length; t += 3)
                (d.Indices[t + 1], d.Indices[t + 2]) = (d.Indices[t + 2], d.Indices[t + 1]);
        }
        return d;
    }

    // Normals the import left to the build (bRecomputeNormals): area-weighted
    // over the triangles sharing a position, for the vertices without one.
    static void SmoothNormals(LodData d)
    {
        var key = new Dictionary<(float, float, float), int>();
        var group = new int[d.Count];
        for (var i = 0; i < d.Count; i++)
        {
            var p = (d.Position[i * 3], d.Position[i * 3 + 1], d.Position[i * 3 + 2]);
            if (!key.TryGetValue(p, out var g))
                key[p] = g = key.Count;
            group[i] = g;
        }
        var sum = new float[key.Count * 3];
        for (var t = 0; t < d.Indices.Length; t += 3)
        {
            int a = (int) d.Indices[t], b = (int) d.Indices[t + 1], c = (int) d.Indices[t + 2];
            var e1 = new FVector(d.Position[b * 3] - d.Position[a * 3], d.Position[b * 3 + 1] - d.Position[a * 3 + 1], d.Position[b * 3 + 2] - d.Position[a * 3 + 2]);
            var e2 = new FVector(d.Position[c * 3] - d.Position[a * 3], d.Position[c * 3 + 1] - d.Position[a * 3 + 1], d.Position[c * 3 + 2] - d.Position[a * 3 + 2]);
            // Unreal's triangles wind clockwise seen from the front.
            var n = e2 ^ e1;
            foreach (var v in new[] { a, b, c })
            {
                sum[group[v] * 3] += n.X;
                sum[group[v] * 3 + 1] += n.Y;
                sum[group[v] * 3 + 2] += n.Z;
            }
        }
        for (var i = 0; i < d.Count; i++)
        {
            if (d.Normal[i * 3] != 0 || d.Normal[i * 3 + 1] != 0 || d.Normal[i * 3 + 2] != 0)
                continue;
            var g = group[i];
            var len = MathF.Sqrt(sum[g * 3] * sum[g * 3] + sum[g * 3 + 1] * sum[g * 3 + 1] + sum[g * 3 + 2] * sum[g * 3 + 2]);
            if (len > 0)
            {
                d.Normal[i * 3] = sum[g * 3] / len;
                d.Normal[i * 3 + 1] = sum[g * 3 + 1] / len;
                d.Normal[i * 3 + 2] = sum[g * 3 + 2] / len;
            }
        }
    }

    // ---- skeletal meshes ----------------------------------------------------------------------

    public static void WriteSkeletal(Session s, USkeletalMesh sk, Report r)
    {
        var m = new MeshData { Kind = "skeletal" };
        var dto = new SkeletalMeshDto(sk, new ExportOptions(meshQuality: EMeshQuality.All, naniteMeshFormat: s.Options.Nanite == "fallback" ? ENaniteMeshFormat.NoNanite : ENaniteMeshFormat.NaniteFirst));
        m.Geometry = s.Source.Cooked ? "render" : "lod-models";
        foreach (var lod in dto.LODs)
            m.Lods.Add(FromDto(lod, lod.IsNanite ? 1 : lod.ScreenSize));
        foreach (var b in dto.Bones)
            m.Bones.Add(new BoneData { Name = b.Name, Parent = b.ParentIndex, Position = b.Transform.Translation, Rotation = b.Transform.Rotation, Scale = b.Transform.Scale3D });
        foreach (var mat in dto.Materials)
        {
            var path = PathOf(mat.Material);
            m.Materials.Add((mat.SlotName, path));
            if (path != null)
            {
                r.Uses.Add(path);
                s.Enqueue(path);
            }
        }
        m.Skeleton = PathOf(sk.Skeleton);
        if (m.Skeleton != null)
            r.Uses.Add(m.Skeleton);
        m.PhysicsAsset = PathOf(sk.PhysicsAsset);
        if (sk.PhysicsAsset is { IsNull: false } && sk.PhysicsAsset.TryLoad<UPhysicsAsset>(out var physics))
            m.Physics = physics;
        foreach (var socket in sk.Sockets)
            if (socket.TryLoad<USkeletalMeshSocket>(out var so))
                m.Sockets.Add((so.SocketName.Text, so.BoneName.Text, so.RelativeLocation, so.RelativeRotation, so.RelativeScale));
        Write(s, sk, m, r);
    }

    // ---- writing ------------------------------------------------------------------------------

    static void Write(Session s, UObject asset, MeshData m, Report r)
    {
        var path = Paths.Package(asset.GetPathName());
        var bin = s.OutPath(path, ".mesh.bin");
        var json = s.OutPath(path, ".mesh.json");
        using var blob = new Blob(bin);
        using var stream = File.Create(json);
        using var w = new Utf8JsonWriter(stream, new JsonWriterOptions { Indented = true });
        w.WriteStartObject();
        w.WriteString("name", asset.Name);
        w.WriteString("path", path);
        w.WriteString("kind", m.Kind);
        w.WriteString("geometry", m.Geometry);
        w.WriteString("bin", Path.GetFileName(bin));
        w.WriteStartObject("nanite");
        w.WriteBoolean("enabled", m.NaniteEnabled);
        w.WriteNumber("fallback_percent", m.NaniteFallbackPercent);
        w.WriteNumber("fallback_error", m.NaniteFallbackError);
        w.WriteNumber("source_triangles", m.SourceTriangles);
        w.WriteEndObject();
        w.WriteStartArray("materials");
        foreach (var (slot, material) in m.Materials)
        {
            w.WriteStartObject();
            w.WriteString("slot", slot);
            if (material != null)
                w.WriteString("material", material);
            w.WriteEndObject();
        }
        w.WriteEndArray();
        w.WriteStartArray("lods");
        foreach (var lod in m.Lods)
        {
            w.WriteStartObject();
            w.WriteNumber("screen_size", lod.ScreenSize);
            w.WriteNumber("vertices", lod.Count);
            w.Range("position", blob.Add<float>(lod.Position));
            w.Range("normal", blob.Add<float>(lod.Normal));
            w.Range("tangent", blob.Add<float>(lod.Tangent));
            w.WriteStartArray("uv");
            foreach (var uv in lod.Uvs)
            {
                var range = blob.Add<float>(uv);
                w.WriteStartArray();
                w.WriteNumberValue(range.Offset);
                w.WriteNumberValue(range.Length);
                w.WriteEndArray();
            }
            w.WriteEndArray();
            if (lod.Colors != null)
                w.Range("color", blob.Add<byte>(lod.Colors));
            if (lod.Joints != null)
            {
                w.Range("joints", blob.Add<ushort>(lod.Joints));
                w.Range("weights", blob.Add<float>(lod.Weights));
            }
            w.Range("indices", blob.Add<uint>(lod.Indices));
            w.WriteStartArray("sections");
            foreach (var (material, first, count) in lod.Sections)
            {
                w.WriteStartObject();
                w.WriteNumber("material", material);
                w.WriteNumber("first", first);
                w.WriteNumber("count", count);
                w.WriteEndObject();
            }
            w.WriteEndArray();
            w.WriteEndObject();
        }
        w.WriteEndArray();
        w.WriteStartArray("reductions");
        foreach (var (lod, percent, screen) in m.Reductions)
        {
            w.WriteStartObject();
            w.WriteNumber("lod", lod);
            w.WriteNumber("percent", percent);
            w.WriteNumber("screen_size", screen);
            w.WriteEndObject();
        }
        w.WriteEndArray();
        w.WriteStartArray("bones");
        foreach (var b in m.Bones)
        {
            w.WriteStartObject();
            w.WriteString("name", b.Name);
            w.WriteNumber("parent", b.Parent);
            w.Floats("position", b.Position.X, b.Position.Y, b.Position.Z);
            w.Floats("rotation", b.Rotation.X, b.Rotation.Y, b.Rotation.Z, b.Rotation.W);
            w.Floats("scale", b.Scale.X, b.Scale.Y, b.Scale.Z);
            w.WriteEndObject();
        }
        w.WriteEndArray();
        w.WriteStartArray("sockets");
        foreach (var (name, bone, position, rotation, scale) in m.Sockets)
        {
            w.WriteStartObject();
            w.WriteString("name", name);
            w.WriteString("bone", bone);
            w.Floats("position", position.X, position.Y, position.Z);
            var q = rotation.Quaternion();
            w.Floats("rotation", q.X, q.Y, q.Z, q.W);
            w.Floats("scale", scale.X, scale.Y, scale.Z);
            w.WriteEndObject();
        }
        w.WriteEndArray();
        WriteCollision(w, blob, m.Collision, "collision");
        if (m.Physics != null)
            PhysicsAssets.Write(w, blob, m.Physics);
        if (m.Skeleton != null)
            w.WriteString("skeleton", m.Skeleton);
        if (m.PhysicsAsset != null)
            w.WriteString("physics_asset", m.PhysicsAsset);
        w.WriteEndObject();
        w.Flush();
        r.Files.Add(Path.GetRelativePath(s.Options.Out, json).Replace('\\', '/'));
        r.Files.Add(Path.GetRelativePath(s.Options.Out, bin).Replace('\\', '/'));
    }

    public static void WriteCollision(Utf8JsonWriter w, Blob blob, FKAggregateGeom? geom, string name)
    {
        w.WriteStartObject(name);
        w.WriteStartArray("boxes");
        foreach (var b in geom?.BoxElems ?? [])
        {
            w.WriteStartObject();
            w.Floats("center", b.Center.X, b.Center.Y, b.Center.Z);
            var q = b.Rotation.Quaternion();
            w.Floats("rotation", q.X, q.Y, q.Z, q.W);
            w.Floats("size", b.X, b.Y, b.Z);
            w.WriteEndObject();
        }
        w.WriteEndArray();
        w.WriteStartArray("spheres");
        foreach (var sp in geom?.SphereElems ?? [])
        {
            w.WriteStartObject();
            w.Floats("center", sp.Center.X, sp.Center.Y, sp.Center.Z);
            w.WriteNumber("radius", sp.Radius);
            w.WriteEndObject();
        }
        w.WriteEndArray();
        w.WriteStartArray("capsules");
        foreach (var c in geom?.SphylElems ?? [])
        {
            w.WriteStartObject();
            w.Floats("center", c.Center.X, c.Center.Y, c.Center.Z);
            var q = c.Rotation.Quaternion();
            w.Floats("rotation", q.X, q.Y, q.Z, q.W);
            w.WriteNumber("radius", c.Radius);
            w.WriteNumber("length", c.Length);
            w.WriteEndObject();
        }
        // s&box has no tapered capsule: the wider end's radius all along.
        foreach (var c in geom?.TaperedCapsuleElems ?? [])
        {
            w.WriteStartObject();
            w.Floats("center", c.Center.X, c.Center.Y, c.Center.Z);
            var q = c.Rotation.Quaternion();
            w.Floats("rotation", q.X, q.Y, q.Z, q.W);
            w.WriteNumber("radius", Math.Max(c.Radius0, c.Radius1));
            w.WriteNumber("length", c.Length);
            w.WriteEndObject();
        }
        w.WriteEndArray();
        w.WriteStartArray("convex");
        foreach (var c in geom?.ConvexElems ?? [])
        {
            if (c.VertexData.Length < 4)
                continue;
            var points = new float[c.VertexData.Length * 3];
            for (var i = 0; i < c.VertexData.Length; i++)
            {
                var p = c.Transform.Scale3D.IsNearlyZero() ? c.VertexData[i] : c.Transform.TransformPosition(c.VertexData[i]);
                points[i * 3] = p.X;
                points[i * 3 + 1] = p.Y;
                points[i * 3 + 2] = p.Z;
            }
            w.WriteStartObject();
            w.Range("points", blob.Add<float>(points));
            w.WriteEndObject();
        }
        w.WriteEndArray();
        w.WriteEndObject();
    }
}
