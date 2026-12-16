// Textures as PNG: an uncooked texture's source image (stored as PNG, JPEG,
// UE Delta or raw pixels in its bulk data), a cooked texture's top mip
// decoded from its platform format.
using System.Runtime.InteropServices;
using System.Text.Json;
using CUE4Parse.UE4.Assets.Exports.Texture;
using CUE4Parse.UE4.Assets.Objects;
using CUE4Parse.UE4.Objects.UObject;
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
            image.SaveAsPng(png, Png);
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
            w.WriteString("compression", Props.Enum(t, "CompressionSettings", "TC_Default"));
            w.WriteString("lod_group", Props.Enum(t, "LODGroup", "TEXTUREGROUP_World"));
            w.WriteBoolean("flip_green", t.GetOrDefault("bFlipGreenChannel", false));
            w.WriteString("address_x", Props.Enum(t, "AddressX", "TA_Wrap"));
            w.WriteString("address_y", Props.Enum(t, "AddressY", "TA_Wrap"));
            w.WriteEndObject();
        }
        r.Files.Add(Path.GetRelativePath(s.Options.Out, png).Replace('\\', '/'));
        r.Files.Add(Path.GetRelativePath(s.Options.Out, json).Replace('\\', '/'));
    }

    static readonly byte[] PngSignature = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

    // Written at the fastest level: toolgun reads them back and converts
    // them, so time matters more than size.
    static readonly SixLabors.ImageSharp.Formats.Png.PngEncoder Png = new() { CompressionLevel = SixLabors.ImageSharp.Formats.Png.PngCompressionLevel.BestSpeed };

    // The source's first slice of its top mip, as PNG.
    static (int, int) WriteSource(UTexture2D t, FStructFallback source, CUE4Parse.UE4.Assets.Objects.FEditorBulkData bulk, string png)
    {
        using var image = SourceImage(source, bulk);
        // Cooked pixels already reflect the build settings. Editor source
        // pixels don't; apply the texture's flip before graph sampling or
        // handing a directly connected normal map to the converter.
        if (t.GetOrDefault("bFlipGreenChannel", false))
            image.ProcessPixelRows(rows =>
            {
                for (var y = 0; y < rows.Height; y++)
                    foreach (ref var p in rows.GetRowSpan(y))
                        p.G = (byte)(255 - p.G);
            });
        image.SaveAsPng(png, Png);
        return (image.Width, image.Height);
    }

    static Image<Rgba32> SourceImage(FStructFallback source, CUE4Parse.UE4.Assets.Objects.FEditorBulkData bulk)
    {
        if (bulk.Flags.HasFlag(EFlags.IsVirtualized))
            throw new UserError("the texture's source is virtualized (kept on a server, not in the package)");
        var data = CompressedBuffer.Decompress(bulk.Payload);
        var width = source.GetOrDefault<int>("SizeX");
        var height = source.GetOrDefault<int>("SizeY");
        var format = Props.Enum(source, "Format", "");
        if (format == "" && source.TryGetValue(out FName[] layers, "LayerFormat") && layers.Length > 0)
            format = layers[0].Text[(layers[0].Text.LastIndexOf(':') + 1)..];
        if (format == "")
            format = "TSF_BGRA8";
        // Older packages keep CompressionFormat as a byte enum without a
        // name, or only bPNGCompressed: the data's own signature decides.
        var compression = Props.Enum(source, "CompressionFormat", "");
        var png = data.Length > 8 && data.AsSpan(0, 8).SequenceEqual(PngSignature);
        var jpeg = data.Length > 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF;
        if (compression is "" or "TSCF_PNG" or "TSCF_JPEG")
            compression = png ? "TSCF_PNG" : jpeg ? "TSCF_JPEG" : "TSCF_None";
        if (compression is "TSCF_PNG" or "TSCF_JPEG")
        {
            var image = Image.Load<Rgba32>(data);
            // Unreal writes a BGRA source into its PNG as if it were RGBA
            // (FTextureSource's "legacy bug", undone the same way there).
            if (compression == "TSCF_PNG" && format == "TSF_BGRA8")
                image.ProcessPixelRows(rows =>
                {
                    for (var y = 0; y < rows.Height; y++)
                        foreach (ref var p in rows.GetRowSpan(y))
                            (p.R, p.B) = (p.B, p.R);
                });
            return image;
        }
        var bytes = BytesPerPixel(format);
        if (compression == "TSCF_UEDELTA")
            UnDelta(data.AsSpan(0, (int) Math.Min(data.Length, (long) width * height * bytes)), width, height, bytes, SampleBytes(format));
        else if (compression != "TSCF_None")
            throw new InvalidDataException($"texture source compression {compression} is not read");
        if (data.Length < (long) width * height * bytes)
            throw new InvalidDataException($"the texture's source holds {data.Length} bytes, a {width}x{height} {format} image needs {(long) width * height * bytes}");
        var raw = new Image<Rgba32>(width, height);
        raw.ProcessPixelRows(rows =>
        {
            for (var y = 0; y < height; y++)
            {
                var row = rows.GetRowSpan(y);
                for (var x = 0; x < width; x++)
                    row[x] = Pixel(data, format, y * width + x);
            }
        });
        return raw;
    }

    static int BytesPerPixel(string format) => format switch
    {
        "TSF_G8" => 1,
        "TSF_G16" or "TSF_R16F" => 2,
        "TSF_R32F" => 4,
        "TSF_RGBA16" or "TSF_RGBA16F" => 8,
        "TSF_RGBA32F" => 16,
        _ => 4,
    };

    // The width of what UE Delta adds up: bytes, or 16- and 32-bit samples.
    static int SampleBytes(string format) => format switch
    {
        "TSF_G16" or "TSF_R16F" or "TSF_RGBA16" or "TSF_RGBA16F" => 2,
        "TSF_R32F" or "TSF_RGBA32F" => 4,
        _ => 1,
    };

    // Undoes TSCF_UEDELTA on the first slice of the top mip, in place: the
    // image is cut into tiles (ImageCoreDelta's AddSplitStridedViewsForDelta,
    // whose cutting is part of the format); each tile's first row is kept as
    // it is and every later row holds its difference from the row above.
    static void UnDelta(Span<byte> image, int width, int height, int bpp, int sample)
    {
        const long minPixelsPerCut = 32768, minPixelsForAnyCut = 136 * 136, cutStrideBytes = 4096, maxCuts = 512;
        static long Cuts(long items)
        {
            if (items <= minPixelsPerCut)
                return 1;
            var cuts = items / minPixelsPerCut;
            while (cuts > maxCuts)
                cuts >>= 1;
            return cuts;
        }
        long stride = (long) width * bpp;
        void Column(Span<byte> img, long x0, long columnWidth)
        {
            var first = Cuts(columnWidth * height);
            var rowsPerCut = (height + first - 1) / first;
            for (long y0 = 0; y0 < height; y0 += rowsPerCut)
                Tile(img, x0 * bpp, columnWidth * bpp, y0, Math.Min(rowsPerCut, height - y0));
        }
        void Tile(Span<byte> img, long offset, long rowBytes, long y0, long rows)
        {
            for (var y = y0 + 1; y < y0 + rows; y++)
            {
                var row = img.Slice((int) (y * stride + offset), (int) rowBytes);
                var up = img.Slice((int) ((y - 1) * stride + offset), (int) rowBytes);
                switch (sample)
                {
                    case 1:
                        for (var i = 0; i < row.Length; i++)
                            row[i] += up[i];
                        break;
                    case 2:
                    {
                        var r = MemoryMarshal.Cast<byte, ushort>(row);
                        var u = MemoryMarshal.Cast<byte, ushort>(up);
                        for (var i = 0; i < r.Length; i++)
                            r[i] = (ushort) (r[i] + u[i] - 0x8080);
                        break;
                    }
                    default:
                    {
                        var r = MemoryMarshal.Cast<byte, uint>(row);
                        var u = MemoryMarshal.Cast<byte, uint>(up);
                        for (var i = 0; i < r.Length; i++)
                            r[i] = unchecked(r[i] + u[i] - 0x80808080u);
                        break;
                    }
                }
            }
        }
        if ((long) width * height <= minPixelsForAnyCut)
            Tile(image, 0, stride, 0, height);
        else if (stride <= cutStrideBytes)
            Column(image, 0, width);
        else
        {
            var parts = (stride + cutStrideBytes - 1) / cutStrideBytes;
            var partBytes = ((stride + parts / 2) / parts + 63) & ~63L;
            var partPixels = partBytes / bpp;
            for (long x0 = 0; x0 < width; x0 += partPixels)
                Column(image, x0, Math.Min(partPixels, width - x0));
        }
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
