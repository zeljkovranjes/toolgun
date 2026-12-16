// Body-track adaptation of sbox-humanoid-mocap-x temporal cleanup.
using System;
using System.Numerics;

namespace HumanoidMocap.Core.Motion;

/// <summary>Pull only samples that leave a local cubic back onto the fit. Steady
/// fast turns and travel are left alone, as are the first and last three samples.</summary>
internal static class CaptureDespike
{
    public const int Window = 7, Passes = 2;
    public const float StartDegrees = 3, FullDegrees = 8, StartCm = 1, FullCm = 3;


    internal static void Apply(Quaternion[] track)
    {
        if (track.Length < Window) return;
        var given = new Quaternion[track.Length];
        for (var pass = 0; pass < Passes; pass++)
            if (Rotations(track, given) == 0) break;
    }

    internal static void Apply(Vector3[] track)
    {
        if (track.Length < Window) return;
        var given = new Vector3[track.Length];
        for (var pass = 0; pass < Passes; pass++)
            if (Positions(track, given, 100) == 0) break;
    }

    /// <summary>Savitzky-Golay weights for the centre of a cubic fitted over seven samples.</summary>
    static readonly double[] Weights = { -2 / 21d, 3 / 21d, 6 / 21d, 7 / 21d, 6 / 21d, 3 / 21d, -2 / 21d };

    /// <summary>Pulls the rotations that leave their neighbours' cubic onto it, fitting on the track as given; returns how many.</summary>
    static int Rotations( Quaternion[] track, Quaternion[] given )
    {
        var frames = track.Length; var half = Window / 2;
        // Sign-continuous so neighbouring quaternions average sensibly.
        for ( var f = 0; f < frames; f++ )
        {
            given[f] = track[f];
            if ( f > 0 && Quaternion.Dot( given[f], given[f - 1] ) < 0 ) given[f] = Quaternion.Negate( given[f] );
        }
        var count = 0;
        // Only frames with a whole window: repeating an end frame bends steady fast motion off its path.
        for ( var f = half; f < frames - half; f++ )
        {
            var fit = Quaternion.Zero;
            for ( var k = -half; k <= half; k++ )
            {
                var q = given[f + k]; var w = (float)Weights[k + half];
                fit = new Quaternion( fit.X + q.X * w, fit.Y + q.Y * w, fit.Z + q.Z * w, fit.W + q.W * w );
            }
            if ( fit.LengthSquared() < 1e-12f ) continue;
            fit = Quaternion.Normalize( fit );
            var off = 2 * MathF.Acos( Math.Clamp( MathF.Abs( Quaternion.Dot( fit, given[f] ) ), 0, 1 ) ) * 180 / MathF.PI;
            var pull = Math.Clamp( (off - StartDegrees) / (FullDegrees - StartDegrees), 0, 1 );
            if ( pull <= 0 ) continue;
            track[f] = Quaternion.Normalize( Quaternion.Slerp( given[f], fit, pull ) );
            count++;
        }
        return count;
    }

    /// <summary>As <see cref="Rotations"/>, for positions with <paramref name="cmPerUnit"/> centimetres to the unit.</summary>
    static int Positions( Vector3[] track, Vector3[] given, float cmPerUnit )
    {
        var frames = track.Length; var half = Window / 2;
        Array.Copy( track, given, frames );
        var count = 0;
        for ( var f = half; f < frames - half; f++ )
        {
            var fit = Vector3.Zero;
            for ( var k = -half; k <= half; k++ ) fit += given[f + k] * (float)Weights[k + half];
            var off = Vector3.Distance( fit, given[f] ) * cmPerUnit;
            var pull = Math.Clamp( (off - StartCm) / (FullCm - StartCm), 0, 1 );
            if ( pull <= 0 ) continue;
            track[f] = Vector3.Lerp( given[f], fit, pull );
            count++;
        }
        return count;
    }
}
