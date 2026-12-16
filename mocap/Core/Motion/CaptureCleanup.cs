using System;
using System.Numerics;
using HumanoidMocap.Core.Mapping;
using HumanoidMocap.Core.Maths;
using static HumanoidMocap.Core.Motion.MotionDocument;

namespace HumanoidMocap.Core.Motion;

/// <summary>Body-only adaptation of sbox-humanoid-mocap-x's MotionCleanup. Repairs
/// precede filtering so an isolated tracking failure cannot leak into its neighbours.</summary>
public static class CaptureCleanup
{
    internal const float DoubtfulConfidence = .5f;
    const double MaximumBridgeSeconds = .3;
    const float SlowDegrees = 120, FastDegrees = 480, SnapDegrees = 45;
    const int SnapSpreadFrames = 3;

    /// <summary>Returns an independent document. Zero bypasses all corrections. A positive
    /// strength enables glitch repair, side-hand clearance and world-space foot plants, and blends in the adaptive
    /// filter up to its full setting (strength 7, 3.5 Hz). Observation tracks are never edited.</summary>
    public static MotionDocument Process(MotionDocument raw, float strength)
    {
        ArgumentNullException.ThrowIfNull(raw);
        if (!float.IsFinite(strength) || strength < 0 || strength > 1)
            throw new ArgumentOutOfRangeException(nameof(strength), "Cleanup strength must be between 0 and 1.");
        var output = raw.Copy(); // validates before copying
        var frames = output.Frames;
        if (strength == 0 || frames.Count == 1) return output;

        // SourceFps may be the video rate rather than the sampled capture rate.
        var steps = new double[frames.Count - 1];
        for (var i = 0; i < steps.Length; i++) steps[i] = frames[i + 1].Time - frames[i].Time;
        Array.Sort(steps);
        var step = steps[steps.Length / 2];
        var rate = Math.Min(1000, 1 / step);
        var cutoff = Math.Min(MocapSmooth.CutoffFromStrength(7), rate * .45);

        // The worker records the picture's pose confidence on the first root. A null
        // score means unknown, not zero. Do not infer an unbounded or prolonged loss.
        var missing = new bool[frames.Count];
        var legsMissing = new bool[frames.Count];
        var inferred = 0;
        for (var j = 0; j < output.Bones.Count; j++)
        {
            var bone = output.Bones[j];
            var leg = bone.Role is BoneRole.UpperLegL or BoneRole.UpperLegR or BoneRole.LowerLegL
                or BoneRole.LowerLegR or BoneRole.FootL or BoneRole.FootR or BoneRole.ToeL or BoneRole.ToeR;
            for (var i = 0; i < frames.Count; i++)
            {
                var f = raw.Frames[i];
                missing[i] = f.Evidence[0] == JointEvidence.Unobserved || f.Confidence?[0] is < DoubtfulConfidence
                    || f.Evidence[j] == JointEvidence.Unobserved || f.Confidence?[j] is < DoubtfulConfidence;
            }
            inferred += Bridge(output, j, missing, step);
            if (leg || bone.Parent < 0)
                for (var i = 0; i < frames.Count; i++) legsMissing[i] |= missing[i];

            // Never filter across a long dropout: padding, extrapolation and angular
            // speed estimates all depend on the neighbouring samples being usable.
            for (var start = 0; start < frames.Count;)
            {
                if (missing[start]) { start++; continue; }
                var end = start + 1;
                while (end < frames.Count && !missing[end]) end++;
                if (end - start >= 3)
                    Filter(output, j, start, end - start, rate, cutoff, strength);
                start = end;
            }
        }

        var planted = 0;
        for (var start = 0; start < frames.Count;)
        {
            if (legsMissing[start]) { start++; continue; }
            var end = start + 1;
            while (end < frames.Count && !legsMissing[end]) end++;
            if (end - start >= 2)
            {
                CaptureSpin.Apply(output, start, end - start);
                CaptureLegSnaps.Apply(output, (float)rate, start, end - start);
            }
            // Solve on the final pose: filtering the root or legs afterwards moves the contacts again.
            if (output.Space == MotionSpace.WorldRelative)
                planted += CaptureGround.Apply(output, start, end - start);
            start = end;
        }
        var cleared = CaptureHandClearance.Apply(output);
        output.Corrections.Add(new MotionCorrection
        {
            Type = "Body tracking repair and speed-adaptive smoothing",
            Start = frames[0].Time, End = frames[^1].Time,
            Settings = new() { ["strength"] = strength, ["inferredJointSamples"] = inferred }
        });
        if (planted > 0)
            output.Corrections.Add(new MotionCorrection
            {
                Type = "World-space foot grounding and plant lock",
                Start = frames[0].Time, End = frames[^1].Time,
                Settings = new() { ["groundedFootSamples"] = planted }
            });
        if (cleared > 0)
            output.Corrections.Add(new MotionCorrection
            {
                Type = "Hanging hand clearance (estimated body outline)",
                Start = frames[0].Time, End = frames[^1].Time,
                Settings = new() { ["adjustedHandSamples"] = cleared }
            });
        output.Validate();
        return output;
    }

    static int Bridge(MotionDocument motion, int bone, bool[] missing, double step)
    {
        var frames = motion.Frames;
        var replaced = 0;
        for (var i = 0; i < frames.Count;)
        {
            if (!missing[i]) { i++; continue; }
            var start = i;
            while (i < frames.Count && missing[i]) i++;
            if (start == 0 || i == frames.Count) continue;
            var a = frames[start - 1]; var b = frames[i];
            var span = b.Time - a.Time;
            if (span - step > MaximumBridgeSeconds + 1e-9 || (i - start) * step > MaximumBridgeSeconds + 1e-9) continue;
            for (var k = start; k < i; k++)
            {
                var f = frames[k];
                var t = (float)((f.Time - a.Time) / span);
                SetRotation(f.Rotations[bone], Quaternion.Normalize(Quaternion.Slerp(Q(a.Rotations[bone]), Q(b.Rotations[bone]), t)));
                Vector3.Lerp(V(a.Positions[bone]), V(b.Positions[bone]), t).CopyTo(f.Positions[bone]);
                f.Evidence[bone] = JointEvidence.InferredGap;
                if (f.Confidence is { } confidence) confidence[bone] = null;
                missing[k] = false;
                replaced++;
            }
        }
        return replaced;
    }

    static void Filter(MotionDocument motion, int bone, int start, int count, double rate, double cutoff, float strength)
    {
        var frames = motion.Frames;
        var root = motion.Bones[bone].Parent < 0;
        var rotations = new Quaternion[count];
        for (var i = 0; i < count; i++) rotations[i] = Q(frames[start + i].Rotations[bone]);
        MocapSmooth.RemoveSpikes(rotations);
        if (root) SpreadSnaps(rotations);
        CaptureDespike.Apply(rotations);

        var smooth = count >= 8 && rate > 1 ? MocapSmooth.Quaternions(rotations, cutoff, rate) : null;
        for (var i = 0; i < count; i++)
        {
            var q = rotations[i];
            if (smooth is not null)
            {
                // Estimate speed on the smooth track, not on the jitter we're trying
                // to remove. Preserve fast kicks, spins and other deliberate actions.
                var left = Math.Max(0, i - 1); var right = Math.Min(count - 1, i + 1);
                var dt = frames[start + right].Time - frames[start + left].Time;
                var speed = MathQ.AngleBetween(smooth[left], smooth[right]) * 180 / Math.PI / dt;
                var x = (float)Math.Clamp((speed - SlowDegrees) / (FastDegrees - SlowDegrees), 0, 1);
                var blend = strength * (1 - x * x * (3 - 2 * x));
                q = Quaternion.Normalize(Quaternion.Slerp(q, smooth[i], blend));
            }
            if (i > 0 && Quaternion.Dot(q, Q(frames[start + i - 1].Rotations[bone])) < 0) q = -q;
            SetRotation(frames[start + i].Rotations[bone], q);
        }
        if (!root) return;

        var positions = new Vector3[count];
        for (var i = 0; i < count; i++) positions[i] = V(frames[start + i].Positions[bone]);
        MocapSmooth.RemoveSpikes(positions, .015f);
        positions = CaptureRootSpikes.Clean(positions, rate);
        CaptureDespike.Apply(positions);
        // Always filter translation, even at speed: a velocity bypass would keep
        // monocular depth jumps. Zero-phase filtering preserves steady travel.
        var path = smooth is not null ? MocapSmooth.Positions(positions, cutoff, rate) : null;
        for (var i = 0; i < count; i++)
        {
            var p = path is null ? positions[i] : Vector3.Lerp(positions[i], path[i], strength);
            p.CopyTo(frames[start + i].Positions[bone]);
        }
    }

    // A sudden flip that persists isn't a single-sample spike. Spread the transition
    // over up to three frames on each side, rather than deleting the new heading.
    static void SpreadSnaps(Quaternion[] q)
    {
        const float threshold = SnapDegrees * MathF.PI / 180;
        for (var i = 1; i < q.Length; i++)
        {
            var turn = MathQ.AngleBetween(q[i - 1], q[i]);
            if (turn <= threshold) continue;
            // Don't slerp across a sustained rapid spin: the window may traverse
            // more than half a revolution, so the shortest arc would run backwards.
            var delta = q[i] * Quaternion.Conjugate(q[i - 1]);
            bool Continues(int other) => MathQ.AngleBetween(delta, q[other] * Quaternion.Conjugate(q[other - 1])) < turn * .5f;
            if ((i > 1 && Continues(i - 1)) || (i + 1 < q.Length && Continues(i + 1))) continue;
            var a = Math.Max(0, i - 1 - SnapSpreadFrames);
            var b = Math.Min(q.Length - 1, i + SnapSpreadFrames);
            for (var k = a + 1; k < b; k++)
                q[k] = Quaternion.Normalize(Quaternion.Slerp(q[a], q[b], (k - a) / (float)(b - a)));
            i = b;
        }
    }

    internal static void SetRotation(float[] channel, Quaternion q)
    {
        channel[0] = q.X; channel[1] = q.Y; channel[2] = q.Z; channel[3] = q.W;
    }
}
