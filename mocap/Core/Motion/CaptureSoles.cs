using System.Numerics;

namespace HumanoidMocap.Core.Motion;

// Each pair describes one support point. Offsets are in the local ankle and
// toe frames and already weighted, so a rolling foot changes the contact patch.
public sealed record CaptureSole(Vector3[] Heel, Vector3[] Forefoot, float[] ToeWeight)
{
    internal CaptureSole Copy() => new((Vector3[])Heel.Clone(), (Vector3[])Forefoot.Clone(), (float[])ToeWeight.Clone());

    internal void Validate()
    {
        if (Heel is not { Length: >= 1 and <= 128 } || Forefoot?.Length != Heel.Length || ToeWeight?.Length != Heel.Length)
            throw new FormatException("Invalid foot support point count.");
        for (var i = 0; i < Heel.Length; ++i)
        {
            if (!(ToeWeight[i] >= 0 && ToeWeight[i] <= 1) || !(Heel[i].LengthSquared() < 1) || !(Forefoot[i].LengthSquared() < 1))
                throw new FormatException("Invalid foot support point.");
        }
    }
}

public sealed record CaptureSoles(CaptureSole Left, CaptureSole Right);
