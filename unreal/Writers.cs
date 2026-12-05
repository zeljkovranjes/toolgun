// Which writer takes an asset, by its class.
using CUE4Parse.UE4.Assets;
using CUE4Parse.UE4.Assets.Exports;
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
