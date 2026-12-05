// The editor's source geometry of a static mesh: an FMeshDescription, kept in
// a UStaticMeshDescriptionBulkData object's virtualized bulk data (an
// FCompressedBuffer, Oodle or LZ4 blocks). Its layout is UE's
// MeshDescription.cpp, MeshElementContainer.h and MeshAttributeArray.h: a map
// of element types (Vertices, VertexInstances, UVs, Edges, Triangles,
// Polygons, PolygonGroups), each with channels of element containers holding
// a validity bit array and named attribute arrays.
using System.Buffers.Binary;
using CUE4Parse.Compression;
using CUE4Parse.UE4.Assets.Exports;
using CUE4Parse.UE4.Assets.Objects;
using CUE4Parse.UE4.Assets.Readers;
using CUE4Parse.UE4.Objects.Core.Compression;
using CUE4Parse.UE4.Objects.Core.Misc;
using CUE4Parse.UE4.Readers;

namespace Toolgun.Unreal;

// UStaticMeshDescriptionBulkData (and its skeletal sibling): tagged properties
// (none), then FMeshDescriptionBulkData: the bulk data, a GUID, bGuidIsHash.
public class UMeshDescriptionBulkData : UObject
{
    public FEditorBulkData? BulkData;

    public override void Deserialize(FAssetArchive Ar, long validPos)
    {
        base.Deserialize(Ar, validPos);
        if (Ar.IsFilterEditorOnly)
            return;
        BulkData = new FEditorBulkData(Ar);
        Ar.Read<FGuid>();
        Ar.ReadBoolean();
    }
}

public static class CompressedBuffer
{
    // The raw bytes of an FCompressedBuffer: one stored block (method None), or
    // big-endian block sizes then Oodle or LZ4 blocks of 1 << BlockSizeExponent
    // raw bytes each (a block as long as its raw size is stored as it is).
    public static byte[] Decompress(FCompressedBuffer buffer)
    {
        var h = buffer.Header;
        var raw = new byte[h.TotalRawSize];
        var data = buffer.Data;
        if (h.Method == FCompressedBufferHeader.EMethod.None)
        {
            Buffer.BlockCopy(data, 0, raw, 0, raw.Length);
            return raw;
        }
        var method = h.Method == FCompressedBufferHeader.EMethod.Oodle ? CompressionMethod.Oodle : CompressionMethod.LZ4;
        var blockSize = 1L << h.BlockSizeExponent;
        var offset = (int) h.BlockCount * 4;
        long written = 0;
        for (var i = 0; i < h.BlockCount; i++)
        {
            var size = (int) BinaryPrimitives.ReadUInt32BigEndian(data.AsSpan(i * 4));
            var rawSize = (int) Math.Min(blockSize, raw.LongLength - written);
            if (size == rawSize)
                Buffer.BlockCopy(data, offset, raw, (int) written, size);
            else
                Compression.Decompress(data, offset, size, raw, (int) written, rawSize, method);
            offset += size;
            written += rawSize;
        }
        return raw;
    }
}

public sealed class MeshAttribute
{
    public required int Type;   // 0 FVector4f, 1 FVector3f, 2 FVector2f, 3 float, 4 int32, 5 bool, 6 FName, 7 FTransform
    public required int Extent; // values per element; 0 for unbounded arrays (not kept)
    public readonly List<Array> Channels = [];
}

public sealed class MeshElements
{
    public int Count;            // elements, valid or not (the bit array's size)
    public bool[] Valid = [];
    public readonly Dictionary<string, MeshAttribute> Attributes = new(StringComparer.OrdinalIgnoreCase);

    public MeshAttribute? Find(params string[] names)
    {
        foreach (var n in names)
            if (Attributes.TryGetValue(n, out var a))
                return a;
        return null;
    }
}

public sealed class MeshDescriptionData
{
    public readonly Dictionary<string, List<MeshElements>> Elements = new(StringComparer.OrdinalIgnoreCase);

    public MeshElements? Get(string name, int channel = 0) =>
        Elements.TryGetValue(name, out var list) && channel < list.Count ? list[channel] : null;

    public static MeshDescriptionData Read(byte[] payload)
    {
        var Ar = new FByteArchive("MeshDescription", payload);
        var d = new MeshDescriptionData();
        var types = Ar.Read<int>();
        for (var t = 0; t < types; t++)
        {
            var name = Ar.ReadFString();
            var channels = Ar.Read<int>();
            var list = new List<MeshElements>(channels);
            for (var c = 0; c < channels; c++)
                list.Add(ReadContainer(Ar));
            d.Elements[name] = list;
        }
        return d;
    }

    static MeshElements ReadContainer(FArchive Ar)
    {
        var e = new MeshElements();
        var bits = Ar.Read<int>();
        var words = Ar.ReadArray<uint>((bits + 31) / 32);
        e.Count = bits;
        e.Valid = new bool[bits];
        for (var i = 0; i < bits; i++)
            e.Valid[i] = (words[i >> 5] & (1u << (i & 31))) != 0;
        Ar.Read<int>(); // NumHoles
        Ar.Read<int>(); // the attribute set's NumElements
        var count = Ar.Read<int>();
        for (var i = 0; i < count; i++)
        {
            var name = Ar.ReadFString();
            var type = (int) Ar.Read<uint>();
            var extent = (int) Ar.Read<uint>();
            var a = new MeshAttribute { Type = type, Extent = extent };
            if (extent == 0)
                SkipUnbounded(Ar, type);
            else
                ReadBounded(Ar, a);
            e.Attributes[name] = a;
        }
        return e;
    }

    static int SizeOf(int type) => type switch
    {
        0 => 16, 1 => 12, 2 => 8, 3 => 4, 4 => 4, 5 => 1,
        _ => throw new NotSupportedException($"mesh attribute type {type} has no fixed size"),
    };

    // TMeshAttributeArraySet: NumElements, per-channel arrays (each its extent
    // and its values, bulk-serialized but for FName and FTransform), the
    // default value and flags.
    static void ReadBounded(FArchive Ar, MeshAttribute a)
    {
        Ar.Read<int>();
        var channels = Ar.Read<int>();
        for (var c = 0; c < channels; c++)
        {
            Ar.Read<int>(); // the array's extent
            switch (a.Type)
            {
                case 6:
                {
                    var n = Ar.Read<int>();
                    var names = new string[n];
                    for (var i = 0; i < n; i++)
                        names[i] = Ar.ReadFString();
                    a.Channels.Add(names);
                    break;
                }
                case 7:
                {
                    var n = Ar.Read<int>();
                    a.Channels.Add(Ar.ReadArray<double>(n * 10));
                    break;
                }
                default:
                {
                    var elementSize = Ar.Read<int>();
                    var n = Ar.Read<int>();
                    var bytes = Ar.ReadBytes(n * elementSize);
                    a.Channels.Add(a.Type switch
                    {
                        4 => MemoryMarshalArray<int>(bytes),
                        5 => bytes.Select(b => b != 0).ToArray(),
                        _ => MemoryMarshalArray<float>(bytes),
                    });
                    break;
                }
            }
        }
        SkipValue(Ar, a.Type); // DefaultValue
        Ar.Read<uint>();       // Flags
    }

    // TMeshUnboundedAttributeArraySet: NumElements, per-channel chunked arrays
    // (chunks of data with start, count and capacity per element), the
    // default value and flags. Not used for building a mesh, so skipped.
    static void SkipUnbounded(FArchive Ar, int type)
    {
        Ar.Read<int>();
        var channels = Ar.Read<int>();
        for (var c = 0; c < channels; c++)
        {
            var chunks = Ar.Read<int>();
            for (var k = 0; k < chunks; k++)
            {
                var n = Ar.Read<int>();
                for (var i = 0; i < n; i++)
                    SkipValue(Ar, type, true);
                var elements = Ar.Read<int>();
                Ar.Position += elements * 12L;
            }
            Ar.Read<int>();       // NumElements
            SkipValue(Ar, type);  // DefaultValue
        }
        SkipValue(Ar, type);
        Ar.Read<uint>();
    }

    static void SkipValue(FArchive Ar, int type, bool inArray = false)
    {
        switch (type)
        {
            case 5: Ar.Position += inArray ? 1 : 4; break;
            case 6: Ar.ReadFString(); break;
            case 7: Ar.Position += 80; break;
            default: Ar.Position += SizeOf(type); break;
        }
    }

    static T[] MemoryMarshalArray<T>(byte[] bytes) where T : unmanaged
    {
        var result = new T[bytes.Length / System.Runtime.CompilerServices.Unsafe.SizeOf<T>()];
        Buffer.BlockCopy(bytes, 0, result, 0, result.Length * System.Runtime.CompilerServices.Unsafe.SizeOf<T>());
        return result;
    }
}
