// Textures as PNG: an uncooked texture's source image (stored as PNG, JPEG
// or raw pixels in its bulk data), a cooked texture's top mip decoded from
// its platform format.
using System.Text.Json;
using CUE4Parse.UE4.Assets.Exports.Texture;
using CUE4Parse.UE4.Assets.Objects;
using CUE4Parse_Conversion.Options;
using CUE4Parse_Conversion.Textures;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.PixelFormats;

namespace Toolgun.Unreal;

public static class Textures
{
    // A texture's pixels (its source in an uncooked package, its top mip
    // decoded in a cooked one): what a landscape's height and weight maps are
    // read from.
    public static Image<Rgba32> Pixels(Session s, UTexture2D t)
    {
        var source = t.GetOrDefault<FStructFallback?>("Source");
        if (!s.Source.Cooked && source != null && t.EditorData is { } bulk)
            return SourceImage(source, bulk);
        var decoded = t.Decode(new ExportOptions()) ?? throw new InvalidDataException($"the texture's {t.Format} data could not be decoded");
        using var image = decoded.ToImage();
        return image.CloneAs<Rgba32>();
    }

    public static void Write(Session s, UTexture2D t, Report r)
    {
        var path = Paths.Package(t.GetPathName());
        var png = s.OutPath(path, ".png");
        int width, height;
        string origin;
        var source = t.GetOrDefault<FStructFallback?>("Source");
        if (!s.Source.Cooked && source != null && t.EditorData is { } bulk)
        {
            (width, height) = WriteSource(t, source, bulk, png);
            origin = "source";
        }
        else
        {
            var decoded = t.Decode(new ExportOptions()) ?? throw new InvalidDataException($"the texture's {t.Format} data could not be decoded");
            using var image = decoded.ToImage();
            image.SaveAsPng(png);
            (width, height) = (decoded.Width, decoded.Height);
            origin = "cooked " + t.Format;
        }
        var json = s.OutPath(path, ".tex.json");
        using (var stream = File.Create(json))
        using (var w = new Utf8JsonWriter(stream, new JsonWriterOptions { Indented = true }))
        {
            w.WriteStartObject();
            w.WriteString("name", t.Name);
            w.WriteString("path", path);
            w.WriteString("image", Path.GetFileName(png));
            w.WriteNumber("width", width);
            w.WriteNumber("height", height);
            w.WriteString("origin", origin);
            w.WriteBoolean("srgb", t.GetOrDefault("SRGB", true));
            w.WriteString("compression", Trim(t.GetOrDefault("CompressionSettings", "TC_Default")));
            w.WriteString("lod_group", Trim(t.GetOrDefault("LODGroup", "TEXTUREGROUP_World")));
            w.WriteBoolean("flip_green", t.GetOrDefault("bFlipGreenChannel", false));
            w.WriteEndObject();
        }
        r.Files.Add(Path.GetRelativePath(s.Options.Out, png).Replace('\\', '/'));
        r.Files.Add(Path.GetRelativePath(s.Options.Out, json).Replace('\\', '/'));
    }

    static string Trim(string enumValue) => enumValue.Contains("::") ? enumValue[(enumValue.LastIndexOf(':') + 1)..] : enumValue;

    static readonly byte[] PngSignature = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

    // The source's first slice of its top mip, as PNG.
    static (int, int) WriteSource(UTexture2D t, FStructFallback source, CUE4Parse.UE4.Assets.Objects.FEditorBulkData bulk, string png)
    {
        using var image = SourceImage(source, bulk);
        image.SaveAsPng(png);
        return (image.Width, image.Height);
    }

    static Image<Rgba32> SourceImage(FStructFallback source, CUE4Parse.UE4.Assets.Objects.FEditorBulkData bulk)
    {
        if (bulk.Flags.HasFlag(EFlags.IsVirtualized))
            throw new UserError("the texture's source is virtualized (kept on a server, not in the package)");
        var data = CompressedBuffer.Decompress(bulk.Payload);
        var width = source.GetOrDefault<int>("SizeX");
        var height = source.GetOrDefault<int>("SizeY");
        var compression = Trim(source.GetOrDefault("CompressionFormat", source.GetOrDefault<bool>("bPNGCompressed") ? "TSCF_PNG" : "TSCF_None"));
        var format = Trim(source.GetOrDefault("Format", "TSF_BGRA8"));
        // Older packages keep CompressionFormat as a byte enum the property
        // reader gives no name for: the data's own signature decides.
        var pngOrJpeg = data.Length > 8 && (data.AsSpan(0, 8).SequenceEqual(PngSignature) || data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF);
        if (compression is "TSCF_PNG" or "TSCF_JPEG" || pngOrJpeg)
            return Image.Load<Rgba32>(data);
        if (compression != "TSCF_None")
            throw new InvalidDataException($"texture source compression {compression} is not read");
        var image = new Image<Rgba32>(width, height);
        image.ProcessPixelRows(rows =>
        {
            for (var y = 0; y < height; y++)
            {
                var row = rows.GetRowSpan(y);
                for (var x = 0; x < width; x++)
                    row[x] = Pixel(data, format, y * width + x);
            }
        });
        return image;
    }

    static Rgba32 Pixel(byte[] d, string format, int i)
    {
        switch (format)
        {
            case "TSF_G8":
                return new Rgba32(d[i], d[i], d[i], 255);
            case "TSF_BGRA8":
            case "TSF_RGBA8_DEPRECATED":
                return format == "TSF_BGRA8" ? new Rgba32(d[i * 4 + 2], d[i * 4 + 1], d[i * 4], d[i * 4 + 3]) : new Rgba32(d[i * 4], d[i * 4 + 1], d[i * 4 + 2], d[i * 4 + 3]);
            case "TSF_BGRE8":
            {
                var e = MathF.Pow(2, d[i * 4 + 3] - 128 - 8);
                return Hdr(d[i * 4 + 2] * e, d[i * 4 + 1] * e, d[i * 4] * e, 1);
            }
            case "TSF_G16":
            {
                var g = (byte) (BitConverter.ToUInt16(d, i * 2) >> 8);
                return new Rgba32(g, g, g, 255);
            }
            case "TSF_RGBA16":
                return new Rgba32((byte) (BitConverter.ToUInt16(d, i * 8) >> 8), (byte) (BitConverter.ToUInt16(d, i * 8 + 2) >> 8), (byte) (BitConverter.ToUInt16(d, i * 8 + 4) >> 8), (byte) (BitConverter.ToUInt16(d, i * 8 + 6) >> 8));
            case "TSF_RGBA16F":
                return Hdr((float) BitConverter.ToHalf(d, i * 8), (float) BitConverter.ToHalf(d, i * 8 + 2), (float) BitConverter.ToHalf(d, i * 8 + 4), (float) BitConverter.ToHalf(d, i * 8 + 6));
            case "TSF_RGBA32F":
                return Hdr(BitConverter.ToSingle(d, i * 16), BitConverter.ToSingle(d, i * 16 + 4), BitConverter.ToSingle(d, i * 16 + 8), BitConverter.ToSingle(d, i * 16 + 12));
            case "TSF_R16F":
            {
                var v = (float) BitConverter.ToHalf(d, i * 2);
                return Hdr(v, v, v, 1);
            }
            case "TSF_R32F":
            {
                var v = BitConverter.ToSingle(d, i * 4);
                return Hdr(v, v, v, 1);
            }
        }
        throw new InvalidDataException($"texture source format {format} is not read");
    }

    // Linear HDR values to sRGB bytes, clamped (s&box reads these as LDR).
    static Rgba32 Hdr(float r, float g, float b, float a)
    {
        static byte C(float v) => (byte) MathF.Round(255 * (v <= 0.0031308f ? 12.92f * Math.Clamp(v, 0, 1) : 1.055f * MathF.Pow(Math.Min(v, 1), 1 / 2.4f) - 0.055f));
        return new Rgba32(C(r), C(g), C(b), (byte) MathF.Round(255 * Math.Clamp(a, 0, 1)));
    }
}
