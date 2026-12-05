// A skeletal mesh's physics asset: each body's shapes on its bone (Unreal's
// bone frame, centimetres) and each constraint's frames and limits.
//
// "physics": {
//   "bodies": [{ "bone", "kinematic", "collision": {boxes, spheres, capsules, convex} }],
//   "constraints": [{ "child", "parent", "child_frame": {position, x, y}, "parent_frame": {...},
//                     "swing1", "swing2", "twist" (degrees), "swing1_motion", "swing2_motion",
//                     "twist_motion" (free, limited or locked), "collision" }]
// }
//
// A limit left at Unreal's default is not stored in the package, so the
// constraint is read from its properties with Unreal's defaults (45 degrees,
// free, axes X and Y) rather than through CUE4Parse's zeroed fields.
using System.Text.Json;
using CUE4Parse.UE4.Assets.Objects;
using CUE4Parse.UE4.Objects.Core.Math;
using CUE4Parse.UE4.Objects.PhysicsEngine;
using CUE4Parse.UE4.Objects.UObject;

namespace Toolgun.Unreal;

public static class PhysicsAssets
{
    public static void Write(Utf8JsonWriter w, Blob blob, UPhysicsAsset asset)
    {
        w.WriteStartObject("physics");
        w.WriteStartArray("bodies");
        foreach (var index in asset.SkeletalBodySetups)
        {
            if (index.IsNull || !index.TryLoad<USkeletalBodySetup>(out var body) || body.BoneName is not { } bone)
                continue;
            w.WriteStartObject();
            w.WriteString("bone", bone.Text);
            w.WriteBoolean("kinematic", body.PhysicsType == EPhysicsType.PhysType_Kinematic);
            Meshes.WriteCollision(w, blob, body.AggGeom, "collision");
            w.WriteEndObject();
        }
        w.WriteEndArray();
        w.WriteStartArray("constraints");
        foreach (var index in asset.ConstraintSetup)
        {
            if (index.IsNull || !index.TryLoad<UPhysicsConstraintTemplate>(out var template))
                continue;
            if (!template.TryGetValue(out FStructFallback instance, "DefaultInstance"))
                continue;
            var child = Name(instance, "ConstraintBone1");
            var parent = Name(instance, "ConstraintBone2");
            if (child == "" || parent == "")
                continue;
            instance.TryGetValue(out FStructFallback profile, "ProfileInstance");
            FStructFallback? cone = null, twist = null;
            profile?.TryGetValue(out cone, "ConeLimit");
            profile?.TryGetValue(out twist, "TwistLimit");
            w.WriteStartObject();
            w.WriteString("child", child);
            w.WriteString("parent", parent);
            Frame(w, "child_frame", instance, "1");
            Frame(w, "parent_frame", instance, "2");
            w.WriteNumber("swing1", Float(cone, "Swing1LimitDegrees", 45));
            w.WriteNumber("swing2", Float(cone, "Swing2LimitDegrees", 45));
            w.WriteNumber("twist", Float(twist, "TwistLimitDegrees", 45));
            w.WriteString("swing1_motion", Motion(cone, "Swing1Motion"));
            w.WriteString("swing2_motion", Motion(cone, "Swing2Motion"));
            w.WriteString("twist_motion", Motion(twist, "TwistMotion"));
            var disabled = profile != null && profile.TryGetValue(out bool off, "bDisableCollision") && off;
            w.WriteBoolean("collision", !disabled);
            w.WriteEndObject();
        }
        w.WriteEndArray();
        w.WriteEndObject();
    }

    static string Name(FStructFallback f, string name) => f.TryGetValue(out FName v, name) && !v.IsNone ? v.Text : "";

    static float Float(FStructFallback? f, string name, float fallback) =>
        f != null && f.TryGetValue(out float v, name) ? v : fallback;

    static string Motion(FStructFallback? f, string name)
    {
        if (f == null || !f.TryGetValue(out FName v, name))
            return "free";
        return v.Text.EndsWith("ACM_Limited") ? "limited" : v.Text.EndsWith("ACM_Locked") ? "locked" : "free";
    }

    static void Frame(Utf8JsonWriter w, string name, FStructFallback f, string which)
    {
        var position = f.TryGetValue(out FVector p, "Pos" + which) ? p : FVector.ZeroVector;
        var x = f.TryGetValue(out FVector a, "PriAxis" + which) && !a.IsNearlyZero() ? a : new FVector(1, 0, 0);
        var y = f.TryGetValue(out FVector b, "SecAxis" + which) && !b.IsNearlyZero() ? b : new FVector(0, 1, 0);
        w.WriteStartObject(name);
        w.Floats("position", position.X, position.Y, position.Z);
        w.Floats("x", x.X, x.Y, x.Z);
        w.Floats("y", y.X, y.Y, y.Z);
        w.WriteEndObject();
    }
}
