// Which writer takes an asset, by its class.
using CUE4Parse.UE4.Assets;
using CUE4Parse.UE4.Assets.Exports;
using CUE4Parse.UE4.Assets.Exports.SkeletalMesh;
using CUE4Parse.UE4.Assets.Exports.StaticMesh;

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
            default:
                r.Error = $"{main.ExportType} is not imported";
                break;
        }
    }
}
