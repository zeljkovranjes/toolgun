// Body-track adaptation of sbox-humanoid-mocap-x temporal cleanup.
using System;
using System.Collections.Generic;
using System.Linq;
using System.Numerics;
using HumanoidMocap.Core.Cleanup;
using HumanoidMocap.Core.Mapping;
using HumanoidMocap.Core.Maths;
using HumanoidMocap.Core.Skeleton;
using SkeletonModel = HumanoidMocap.Core.Skeleton.Skeleton;

namespace HumanoidMocap.Core.Motion;
using Vector3 = System.Numerics.Vector3;

/// <summary>Removes leg snaps: a thigh, shin or foot that turns far more in one frame than in the frames around it. They came
/// from the body network losing an ankle where the legs cross and finding it again a step away (karate: the shin turned 52
/// degrees in one frame between frames of 9-15), from the foot lock and the floor sit, and from the thigh twisting about itself
/// for a frame. Each snap is spread over its neighbouring frames by interpolating across a window widened until it settles;
/// planted feet are put back where they were by leg IK, so the leg moves smoothly and the foot does not slide. A quick move
/// stays quick but no longer happens between two frames; sustained fast motion (a kick) turns fast in its neighbouring frames
/// as well and is left alone. Knee-position acceleration also catches small-angle releases from full extension.</summary>
internal static class CaptureLegSnaps
{
    /// <summary>A snap turns more than this (degrees per frame at 30 frames per second)...</summary>
    public const float MinimumDegrees = 12;
    /// <summary>...and more than this many times the median turn of the four frames on each side, plus <see cref="MarginDegrees"/>.</summary>
    public const float NeighbourRatio = 3, MarginDegrees = 4;
    const int Neighbours = 4;
    const int MaximumHalfWindow = 8;
    /// <summary>A planted foot moving slower than this (metres per second) is held exactly where it was.</summary>
    const float StillSpeed = .3f;
    const int HoldEase = 3, MaximumRounds = 4;
    // Rotation-only checks miss a knee releasing from full extension: a modest turn
    // can move the knee several centimetres between otherwise smooth frames.
    const float KneeAccelerationMetres = .04f, KneeAccelerationMarginMetres = .01f;

    // Base captures already contain the role map and parent-first local transforms.
    // Build FK only for the two leg chains and their ancestors, in metres.
    internal static void Apply(MotionDocument document, float fps, int start, int count)
    {
        var roles = new[]
        {
            new[] { BoneRole.UpperLegL, BoneRole.LowerLegL, BoneRole.FootL, BoneRole.ToeL },
            new[] { BoneRole.UpperLegR, BoneRole.LowerLegR, BoneRole.FootR, BoneRole.ToeR }
        };
        var legs = new List<int[]>();
        var needed = new SortedSet<int>();
        foreach (var side in roles)
        {
            var indices = Array.ConvertAll(side, r => document.Bones.FindIndex(b => b.Role == r));
            if (indices[0] < 0 || indices[1] < 0 || indices[2] < 0) continue;
            if (indices[3] < 0) Array.Resize(ref indices, 3);
            foreach (var bone in indices)
                for (var j = bone; j >= 0 && needed.Add(j); j = document.Bones[j].Parent) { }
            legs.Add(indices);
        }
        if (legs.Count == 0) return;

        var source = needed.ToArray();
        var rig = SkeletonModel.Create(Array.ConvertAll(source, j =>
        {
            var b = document.Bones[j];
            return new BoneDefinition(b.Name, b.Parent < 0 ? null : document.Bones[b.Parent].Name,
                new XForm(MotionDocument.V(b.RestPosition), MotionDocument.Q(b.RestRotation)));
        }));
        float[]?[] planted = new float[source.Length][];
        for (var j = 0; j < source.Length; j++)
            planted[j] = document.StationaryJoints.Find(t => t.Bone == rig[j].Name)?.Probability;
        foreach (var chain in legs)
            for (var j = 0; j < chain.Length; j++) chain[j] = Array.BinarySearch(source, chain[j]);
        var frames = new List<XForm[]>(count);
        for (var i = start; i < start + count; i++)
        {
            var f = document.Frames[i];
            frames.Add(Array.ConvertAll(source,
                j => new XForm(MotionDocument.V(f.Positions[j]), MotionDocument.Q(f.Rotations[j]))));
        }
        var world = frames.Select(f => new XForm[rig.Count]).ToArray();
        for (var f = 0; f < frames.Count; f++) FkUtil.ToWorld(frames[f], rig, world[f]);
        for (var round = 0; round < MaximumRounds; round++)
            if (Pass(frames, world, rig, legs, fps, planted, start) == 0) break;

        foreach (var chain in legs)
            foreach (var bone in chain)
                for (var f = 0; f < frames.Count; f++)
                    CaptureCleanup.SetRotation(document.Frames[start + f].Rotations[source[bone]], frames[f][bone].Rot);
    }

    static int Pass(List<XForm[]> frames, XForm[][] world, SkeletonModel rig, List<int[]> legs,
        float fps, float[]?[] planted, int offset)
    {
        var count = frames.Count;
        var scale = fps / 30;
        var smoothed = 0;
        foreach (var chain in legs)
        {
            if ( count == 2 )
            {
                // With no surrounding samples there is no reliable endpoint. Split the correction
                // evenly so a trimmed two-frame clip cannot retain an arbitrary one-frame jump.
                foreach ( var bone in chain )
                {
                    var first = world[0][bone].Rot;
                    var last = world[1][bone].Rot;
                    var turn = Angle( first, last ) * scale;
                    if ( turn <= MinimumDegrees ) continue;
                    var inset = (1 - (MinimumDegrees - .01f) / turn) / 2;
                    for ( var f = 0; f < 2; f++ )
                    {
                        var goal = Quaternion.Slerp( first, last, f == 0 ? inset : 1 - inset );
                        var parent = rig[bone].ParentIndex;
                        frames[f][bone].Rot = MathQ.Normalize( Quaternion.Inverse( parent < 0 ? Quaternion.Identity : world[f][parent].Rot ) * goal );
                        FkUtil.ToWorld( frames[f], rig, world[f] );
                    }
                    smoothed += 2;
                }
                continue;
            }
            // A planted joint is held where it was when it is still: its steps to the planted frames beside it are slow.
            // A planted joint that moves keeps its smoothed path, or its jump would stay.
            bool[] Held( int bone )
            {
                var track = planted[bone];
                if ( track is null ) return new bool[count];
                bool Marked( int f ) => track[offset + f] >= .5f;
                bool Still( int k ) => k >= 1 && k < count && Marked( k - 1 ) && Marked( k ) && Vector3.Distance( world[k][bone].Pos, world[k - 1][bone].Pos ) * fps <= StillSpeed;
                var held = new bool[count];
                for ( var f = 0; f < count; f++ )
                    held[f] = Marked( f ) && (Still( f ) || Still( f + 1 )) && (f < 1 || !Marked( f - 1 ) || Still( f )) && (f + 1 >= count || !Marked( f + 1 ) || Still( f + 1 ));
                return held;
            }
            // How firmly each joint is put back: fully where it is held, easing off over HoldEase frames, so switching between the
            // held place and the smoothed path never jumps.
            float[] Ease( bool[] held )
            {
                var weight = new float[count];
                for ( var f = 0; f < count; f++ )
                    for ( var k = Math.Max( 0, f - HoldEase ); k <= Math.Min( count - 1, f + HoldEase ); k++ )
                        if ( held[k] ) { var x = 1 - Math.Abs( k - f ) / (HoldEase + 1f); weight[f] = Math.Max( weight[f], x * x * (3 - 2 * x) ); }
                return weight;
            }
            var ankleHeld = Ease( Held( chain[2] ) ); var toeHeld = Ease( chain.Length > 3 ? Held( chain[3] ) : new bool[count] );
            // Each bone's whole turn, and the direction it points (to the next joint down): a swing hidden in a twist counts.
            var measures = new List<Func<XForm[], XForm[], float>>();

            for ( var j = 0; j < chain.Length; j++ )
            {
                var bone = chain[j]; measures.Add( ( a, b ) => Angle( a[bone].Rot, b[bone].Rot ) );
                if ( j + 1 < chain.Length ) { var child = chain[j + 1]; measures.Add( ( a, b ) => Direction( a[child].Pos - a[bone].Pos, b[child].Pos - b[bone].Pos ) ); }
            }
            float Turn( Func<XForm[], XForm[], float> measure, int f ) => measure( world[f - 1], world[f] ) * scale;
            float KneeAcceleration( int f )
            {
                Vector3 Relative( int k ) => world[k][chain[1]].Pos - world[k][chain[0]].Pos;
                return (Relative( f + 1 ) - 2 * Relative( f ) + Relative( f - 1 )).Length() * scale * scale;
            }
            bool SustainedTurn( int start )
            {
                if ( start < 1 || start + 2 >= count ) return false;
                var minimum = float.PositiveInfinity;
                var maximum = 0f;
                for ( var k = start; k < start + 3; k++ )
                {
                    var turn = Direction( world[k - 1][chain[1]].Pos - world[k - 1][chain[0]].Pos,
                        world[k][chain[1]].Pos - world[k][chain[0]].Pos ) * scale;
                    minimum = Math.Min( minimum, turn );
                    maximum = Math.Max( maximum, turn );
                }
                return minimum >= MinimumDegrees && minimum >= maximum * .8f;
            }
            bool IsSnap( int f )
            {
                if ( f < 1 || f >= count ) return false;
                foreach ( var measure in measures )
                {
                    var turn = Turn( measure, f ); if ( turn <= MinimumDegrees ) continue;
                    var around = new List<float>();
                    for ( var k = Math.Max( 1, f - Neighbours ); k <= Math.Min( count - 1, f + Neighbours ); k++ ) if ( k != f ) around.Add( Turn( measure, k ) );
                    around.Sort(); var median = around.Count == 0 ? 0 : around.Count % 2 == 1 ? around[around.Count / 2] : (around[around.Count / 2 - 1] + around[around.Count / 2]) / 2;
                    if ( turn > NeighbourRatio * median + MarginDegrees ) return true;
                }
                if ( f + 1 >= count ) return false;
                // Preserve the onset and stop of a sustained fast kick. Its acceleration
                // differs from its steady middle even when the motion is intentional.
                if ( SustainedTurn( f - 2 ) || SustainedTurn( f + 1 ) ) return false;
                var acceleration = KneeAcceleration( f );
                if ( acceleration <= KneeAccelerationMetres ) return false;
                var neighbours = new List<float>();
                for ( var k = Math.Max( 1, f - Neighbours ); k <= Math.Min( count - 2, f + Neighbours ); k++ )
                    if ( k != f ) neighbours.Add( KneeAcceleration( k ) );
                neighbours.Sort();
                var typical = neighbours.Count == 0 ? 0 : neighbours[neighbours.Count / 2];
                return acceleration > NeighbourRatio * typical + KneeAccelerationMarginMetres;
            }
            // One snap at a time: the frames around it are interpolated (world rotations, down the leg) between the two
            // frames just outside, over a window widened until no snap is left in or next to it. A widening window always
            // settles, where averaging neighbours only pushed part of the jump to the next frame.
            var cursor = 1;
            for ( var guard = 0; guard < count; guard++ )
            {
                while ( cursor < count && !IsSnap( cursor ) ) cursor++;
                if ( cursor == count ) break;
                var t = cursor++;
                var saved = new Dictionary<int, XForm[]>(); var fixedIt = false;
                var befores = new Dictionary<int, XForm[]>();
                // First keeping the planted ankle and toe in place; if no window settles that way, only the ankle (the heel rolls
                // over a toe that slid), then only the toe (the heel lifts), and last neither. Letting both go at once slid feet
                // that only needed to roll.
                for ( var attempt = 0; attempt < 4 * (MaximumHalfWindow - 1) && !fixedIt; attempt++ )
                {
                    // A failed large window must be fully undone before trying a smaller one
                    // with different contact constraints, including its cached world transforms.
                    foreach ( var (f, original) in saved )
                    {
                        Array.Copy( original, frames[f], rig.Count );
                        Array.Copy( befores[f], world[f], rig.Count );
                    }
                    var hold = attempt / (MaximumHalfWindow - 1); var half = 2 + attempt % (MaximumHalfWindow - 1);
                    int a = Math.Max( 0, t - half ), b = Math.Min( count - 1, t + half - 1 );
                    for ( var f = a + 1; f < b; f++ )
                    {
                        if ( !saved.ContainsKey( f ) )
                        {
                            saved[f] = frames[f].ToArray();
                            befores[f] = world[f].ToArray();
                        }
                    }
                    float AnkleWeight( int f ) => hold is 0 or 1 ? ankleHeld[f] : 0;
                    float ToeWeight( int f ) => hold is 0 or 2 ? toeHeld[f] : 0;
                    // The foot turns between the frames where it is fully held too, not only between the window's ends: slerping
                    // past them turned it away and the hold then turned it back in one frame.
                    bool Key( int f ) => f <= a || f >= b || Math.Min( AnkleWeight( f ), ToeWeight( f ) ) >= 1;
                    Quaternion KeyRotation( int f, int bone ) => f <= a ? world[a][bone].Rot : f >= b ? world[b][bone].Rot : befores[f][bone].Rot;
                    for ( var f = a + 1; f < b; f++ )
                    {
                        var before = befores[f];
                        int previous = f - 1, next = f + 1;
                        while ( !Key( previous ) ) previous--;
                        while ( !Key( next ) ) next++;
                        foreach ( var bone in chain )
                        {
                            var foot = bone == chain[2] || chain.Length > 3 && bone == chain[3];
                            var goal = !foot ? Quaternion.Slerp( world[a][bone].Rot, world[b][bone].Rot, (f - a) / (float)(b - a) )
                                : Key( f ) ? before[bone].Rot
                                : Quaternion.Slerp( KeyRotation( previous, bone ), KeyRotation( next, bone ), (f - previous) / (float)(next - previous) );
                            var parent = rig[bone].ParentIndex;
                            var parentRot = parent < 0 ? Quaternion.Identity : world[f][parent].Rot;
                            frames[f][bone] = new XForm( frames[f][bone].Pos, MathQ.Normalize( Quaternion.Inverse( parentRot ) * goal ) );
                            FkUtil.ToWorld( frames[f], rig, world[f] );
                        }
                        // A planted foot stays exactly where it was: the smoothed leg is brought back onto it.
                        var ankleWeight = AnkleWeight( f ); var toeWeight = ToeWeight( f );
                        if ( ankleWeight > 0 || toeWeight > 0 ) Replant( frames[f], rig, chain, before, world[f], ankleWeight, toeWeight );
                    }
                    fixedIt = Enumerable.Range( a, b - a + 2 ).All( f => !IsSnap( f ) );
                    if ( fixedIt ) { smoothed += b - a - 1; cursor = b + 2; }
                }
                // Left as it was when no window settles it (a turn at the clip's very edge).
                if ( !fixedIt )
                {
                    foreach ( var (f, original) in saved ) { frames[f] = original; FkUtil.ToWorld( frames[f], rig, world[f] ); }
                    }
            }
        }
        return smoothed;
    }

    /// <summary>Puts the planted joints back where they were: the ankle by two-bone IK (bending in the smoothed knee's plane),
    /// the toe by turning the foot about the ankle. A joint that is not planted keeps its smoothed motion, so a foot that
    /// snapped flat in one frame on its heel now rolls over a few.</summary>
    static void Replant( XForm[] frame, SkeletonModel rig, int[] chain, XForm[] before, XForm[] world, float ankleHeld, float toeHeld )
    {
        int hip = chain[0], knee = chain[1], ankle = chain[2]; int? toe = chain.Length > 3 ? chain[3] : null;
        var smoothedFoot = world[ankle].Rot;
        var footVector = toe is int t0 ? world[t0].Pos - world[ankle].Pos : Vector3.Zero;
        // The ankle goes to its held place, or where the smoothed foot puts it behind a held toe, as firmly as each is held.
        var behindToe = toe is int t1 ? before[t1].Pos - footVector : world[ankle].Pos;
        var goal = Vector3.Lerp( Vector3.Lerp( world[ankle].Pos, behindToe, toeHeld ), before[ankle].Pos, ankleHeld );
        var bend = Vector3.Cross( world[knee].Pos - world[hip].Pos, world[ankle].Pos - world[knee].Pos );
        var ik = TwoBoneIk.Solve( world[hip].Pos, world[knee].Pos, world[ankle].Pos, goal, soften: 0, stableBendAxis: bend.LengthSquared() > 1e-10f ? bend : null );
        EffectorIk.ApplyWorldDeltas( frame, rig, hip, knee, ankle, ik.UpperWorldDelta, ik.LowerWorldDelta, world );
        FkUtil.ToWorld( frame, rig, world );
        var footRotation = smoothedFoot;
        if ( toe is int t2 && footVector.LengthSquared() > 1e-10f && Math.Min( ankleHeld, toeHeld ) > 0 )
            footRotation = MathQ.Normalize( Quaternion.Slerp( Quaternion.Identity, MathQ.FromTo( footVector, before[t2].Pos - world[ankle].Pos ), Math.Min( ankleHeld, toeHeld ) ) * smoothedFoot );
        var parent = rig[ankle].ParentIndex;
        frame[ankle] = new XForm( frame[ankle].Pos, MathQ.Normalize( Quaternion.Inverse( parent < 0 ? Quaternion.Identity : world[parent].Rot ) * footRotation ) );
        FkUtil.ToWorld( frame, rig, world );
    }

    static float Direction( Vector3 a, Vector3 b )
        => a.LengthSquared() < 1e-12f || b.LengthSquared() < 1e-12f ? 0
            : MathF.Acos( Math.Clamp( Vector3.Dot( Vector3.Normalize( a ), Vector3.Normalize( b ) ), -1f, 1f ) ) * 180 / MathF.PI;
    static float Angle( Quaternion a, Quaternion b )
        => 2 * MathF.Acos( Math.Clamp( MathF.Abs( Quaternion.Dot( MathQ.Normalize( a ), MathQ.Normalize( b ) ) ), 0f, 1f ) ) * 180 / MathF.PI;
}
