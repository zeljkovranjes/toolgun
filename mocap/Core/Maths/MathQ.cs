#nullable enable annotations

using System;
using System.Numerics;

namespace HumanoidMocap.Core.Maths;

using Vector3 = System.Numerics.Vector3;

/// <summary>
/// Quaternion algebra helpers used throughout the retargeting pipeline.
/// All angles are radians; quaternions are XYZW (<see cref="System.Numerics.Quaternion"/> native);
/// <c>a * b</c> applies <c>b</c> first (column-vector convention).
/// </summary>
public static class MathQ
{
    private const float NearZeroLengthSq = 1e-12f;

    /// <summary>
    /// Defensively normalizes a quaternion. Returns <see cref="Quaternion.Identity"/> when the
    /// input has near-zero length or non-finite components instead of producing NaNs.
    /// </summary>
    public static Quaternion Normalize(Quaternion q)
    {
        var lengthSq = q.LengthSquared();
        if (!float.IsFinite(lengthSq) || lengthSq < NearZeroLengthSq)
            return Quaternion.Identity;
        return Quaternion.Multiply(q, 1f / MathF.Sqrt(lengthSq));
    }

    /// <summary>
    /// Shortest-arc rotation taking direction <paramref name="a"/> onto direction <paramref name="b"/>
    /// (magnitudes are ignored). For antiparallel inputs a 180° rotation about a stable axis
    /// perpendicular to <paramref name="a"/> is returned. Near-zero inputs yield identity.
    /// </summary>
    public static Quaternion FromTo(Vector3 a, Vector3 b)
    {
        if (a.LengthSquared() < NearZeroLengthSq || b.LengthSquared() < NearZeroLengthSq)
            return Quaternion.Identity;

        var an = Vector3.Normalize(a);
        var bn = Vector3.Normalize(b);
        var dot = Vector3.Dot(an, bn);

        if (dot >= 1f - 1e-8f)
            return Quaternion.Identity;

        if (dot <= -1f + 1e-7f)
        {
            // Antiparallel: any axis perpendicular to a works; pick a stable one.
            return Quaternion.CreateFromAxisAngle(Perpendicular(an), MathF.PI);
        }

        // q = (a x b, 1 + a·b), normalized — the half-angle construction of the shortest arc.
        var cross = Vector3.Cross(an, bn);
        return Normalize(new Quaternion(cross.X, cross.Y, cross.Z, 1f + dot));
    }

    /// <summary>
    /// Geodesic angle between two rotations in radians, in [0, π], invariant under the
    /// q / -q double cover (so <c>AngleBetween(q, -q) == 0</c>).
    /// </summary>
    public static float AngleBetween(Quaternion a, Quaternion b)
    {
        // Use atan2 on the delta rotation rather than acos on the dot product: acos is
        // ill-conditioned near 0°, atan2 is accurate over the whole range.
        var delta = Quaternion.Conjugate(Normalize(a)) * Normalize(b);
        var sinHalf = MathF.Sqrt(delta.X * delta.X + delta.Y * delta.Y + delta.Z * delta.Z);
        var cosHalf = MathF.Abs(delta.W); // |W| folds the q / -q double cover.
        return 2f * MathF.Atan2(sinHalf, cosHalf);
    }

    /// <summary>
    /// Angle between two directions in radians, in [0, π] (magnitudes are ignored).
    /// Near-zero inputs yield 0. Uses atan2, which stays accurate near 0 and π where
    /// acos of the dot product loses precision.
    /// </summary>
    public static float AngleBetween(Vector3 a, Vector3 b)
    {
        if (a.LengthSquared() < NearZeroLengthSq || b.LengthSquared() < NearZeroLengthSq)
            return 0f;
        return MathF.Atan2(Vector3.Cross(a, b).Length(), Vector3.Dot(a, b));
    }

    /// <summary>Stable unit vector perpendicular to <paramref name="unit"/> (assumed normalized).
    /// Internal so geometry passes (e.g. <c>TwoBoneIk</c>) reuse one implementation.</summary>
    internal static Vector3 Perpendicular(Vector3 unit)
    {
        var p = Vector3.Cross(unit, Vector3.UnitX);
        if (p.LengthSquared() < 1e-6f)
            p = Vector3.Cross(unit, Vector3.UnitY);
        return Vector3.Normalize(p);
    }
}
