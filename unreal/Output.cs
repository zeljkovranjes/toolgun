// What export writes, in Unreal's own space (centimetres, Z up, X forward,
// Y right: left-handed); toolgun converts to s&box's.
//
// <id>.mesh.json + <id>.mesh.bin   a static or skeletal mesh: levels of detail
//     (vertex streams and triangle lists by offset into the .bin), material
//     slots, bones, sockets, simple collision and Nanite settings
// <id>.png + <id>.tex.json         a texture and how the engine used it
// <id>.mat.json                    a material or instance, flattened over its
//     parents, in the shape FModel writes (Type, Name, Properties with
//     TextureParameterValues, ScalarParameterValues, VectorParameterValues)
// <id>.anim.json + <id>.anim.bin   an animation sampled per frame per bone
// <id>.skel.json                   a skeleton's bones
// <id>.map.json                    a level's actors with world transforms
//
// <id> is the package path without its leading slash (Game/Props/SM_Chair).
using System.Runtime.InteropServices;
using System.Text.Json;

namespace Toolgun.Unreal;

// A growing .bin: arrays appended at 16-byte boundaries, each written to the
// JSON as [offset, byte length].
public sealed class Blob : IDisposable
{
    readonly FileStream _stream;
    public Blob(string path) => _stream = File.Create(path);

    public (long Offset, long Length) Add<T>(ReadOnlySpan<T> values) where T : unmanaged
    {
        var pad = (16 - _stream.Position % 16) % 16;
        for (var i = 0; i < pad; i++)
            _stream.WriteByte(0);
        var offset = _stream.Position;
        var bytes = MemoryMarshal.AsBytes(values);
        _stream.Write(bytes);
        return (offset, bytes.Length);
    }

    public void Dispose() => _stream.Dispose();
}

public static class Trace
{
    static readonly bool On = Environment.GetEnvironmentVariable("TOOLGUN_UNREAL_TRACE") != null;
    public static void Log(string line)
    {
        if (On)
            Console.Error.WriteLine("trace: " + line);
    }
}

public static class JsonOut
{
    public static void Range(this Utf8JsonWriter w, string name, (long Offset, long Length) r)
    {
        w.WriteStartArray(name);
        w.WriteNumberValue(r.Offset);
        w.WriteNumberValue(r.Length);
        w.WriteEndArray();
    }

    public static void Floats(this Utf8JsonWriter w, string name, params double[] values)
    {
        w.WriteStartArray(name);
        foreach (var v in values)
            w.WriteNumberValue(double.IsFinite(v) ? Math.Round(v, 6) : 0);
        w.WriteEndArray();
    }

}
