// Which writer takes an asset, by its class.
using CUE4Parse.UE4.Assets;
using CUE4Parse.UE4.Assets.Exports;
using CUE4Parse.UE4.Objects.UObject;
using CUE4Parse.UE4.Assets.Exports.SkeletalMesh;
using CUE4Parse.UE4.Assets.Exports.StaticMesh;
using CUE4Parse.UE4.Assets.Exports.Texture;

namespace Toolgun.Unreal;

public static class Writers
{
    public static void Write(Session s, IPackage package, UObject main, Report r)
    {
        switch (main)
        {
            case UStaticMesh sm:
                Meshes.WriteStatic(s, sm, r);
                break;
            case USkeletalMesh sk:
                Meshes.WriteSkeletal(s, sk, r);
                break;
            case UTexture2D t:
                Textures.Write(s, t, r);
                break;
            case CUE4Parse.UE4.Assets.Exports.Animation.UAnimSequence seq:
                Animations.Write(s, package, seq, r);
                break;
            case not null when main.ExportType == "World":
                Maps.Write(s, package, main, r);
                break;
            case not null when main.ExportType.StartsWith("Material") && main.ExportType != "MaterialParameterCollection":
                Materials.Write(s, package, main, r);
                break;
            default:
                r.Error = $"{main.ExportType} is not imported";
                break;
        }
    }
}

public static class Props
{
    // An enum property's value without its type ("ELightUnits::Candelas" is
    // Candelas), fallback when it is unset or kept as a bare number. Asking
    // GetOrDefault for a string gives the fallback for every enum.
    public static string Enum(IPropertyHolder h, string name, string fallback) =>
        h.TryGetValue(out FName v, name) ? Enum(v, fallback) : fallback;

    public static string Enum(FName v, string fallback)
    {
        if (v.IsNone || v.Text == "")
            return fallback;
        var text = v.Text;
        return text[(text.LastIndexOf(':') + 1)..];
    }
}
