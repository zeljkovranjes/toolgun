using System;
using System.Collections.Generic;
using System.Numerics;
using HumanoidMocap.Core.Cleanup;
using HumanoidMocap.Core.Mapping;
using HumanoidMocap.Core.Maths;
using HumanoidMocap.Core.Skeleton;
using SkeletonModel = HumanoidMocap.Core.Skeleton.Skeleton;
using static HumanoidMocap.Core.Motion.MotionDocument;

namespace HumanoidMocap.Core.Motion;

/// <summary>Plant the native capture's skinned feet on Y=0, after all filtering.
/// Predictions describe stillness, not height: even a very confident prediction
/// on a raised foot isn't a plant.</summary>
internal static class CaptureGround
{
    // Distances and speeds below are in leg lengths and leg lengths per second.
    sealed record Leg(int Hip, int Knee, int Ankle, int Toe, float Length,
        float[]? AnkleProbability, float[]? ToeProbability, CaptureSole? Sole, Sample[] Samples);

    struct Sample
    {
        public Vector3 Ankle, Toe;
        public Quaternion AnkleRotation, ToeRotation;
        public float Height;
        public int Lowest;
        public bool Planted;
        public int Pivot; // 1 = toe, -1 = ankle, 0 = free to slide
        public readonly Vector3 Point(CaptureSole? sole, int vertex) => sole is null ? (Pivot == 1 ? Toe : Ankle)
            : Ankle + Vector3.Transform(sole.Heel[vertex], AnkleRotation)
                + Vector3.Transform(sole.Forefoot[vertex], ToeRotation) + (Toe - Ankle) * sole.ToeWeight[vertex];
        public float Lock;
        public Vector3 Shift;
    }

    // Older GVHMR files carry the same SMPL-X joints, but not the shaped skin.
    // Approximate its neutral heel, ball and toe extents, scaled by shin length.
    static CaptureSole NeutralSole(float shin, Vector3 toe)
    {
        var scale = shin / .407f;
        var ball = new Vector3(.8f * toe.X, -.076f * scale, .108f * scale);
        var side = Vector3.UnitX * (.038f * scale);
        return new(
            [new Vector3(0, -.072f, -.034f) * scale, ball - side, ball + side, Vector3.Zero, Vector3.Zero],
            [Vector3.Zero, Vector3.Zero, Vector3.Zero, -.018f * scale * Vector3.UnitY, new Vector3(.4f * toe.X, -.01f * scale, .075f * scale)],
            [0, 0, 0, 1, 1]);
    }

    static void Measure(ref Sample s, CaptureSole? sole)
    {
        if (sole is null)
        {
            s.Height = Math.Min(s.Ankle.Y, s.Toe.Y);
            return;
        }
        // The local vertex offsets already include their skin weights. Project onto
        // up in the two bone frames: only the winning vertex needs full XYZ later.
        var heelUp = Vector3.Transform(Vector3.UnitY, Quaternion.Conjugate(s.AnkleRotation));
        var toeUp = Vector3.Transform(Vector3.UnitY, Quaternion.Conjugate(s.ToeRotation));
        s.Height = float.PositiveInfinity;
        for (var j = 0; j < sole.ToeWeight.Length; j++)
        {
            var y = s.Ankle.Y + Vector3.Dot(sole.Heel[j], heelUp) + Vector3.Dot(sole.Forefoot[j], toeUp)
                + (s.Toe.Y - s.Ankle.Y) * sole.ToeWeight[j];
            if (y < s.Height) { s.Height = y; s.Lowest = j; }
        }
    }

    internal static int Apply(MotionDocument doc, int start, int count)
    {
        var legs = new List<Leg>(2);
        void AddLeg(BoneRole thigh, BoneRole shin, BoneRole foot, BoneRole ball)
        {
            int Find(BoneRole role) => doc.Bones.FindIndex(b => b.Role == role);
            float[]? Track(int j) => doc.StationaryJoints.Find(t => t.Bone == doc.Bones[j].Name)?.Probability;
            int hip = Find(thigh), knee = Find(shin), ankle = Find(foot), toe = Find(ball);
            if (hip < 0 || knee < 0 || ankle < 0 || doc.Bones[knee].Parent != hip || doc.Bones[ankle].Parent != knee) return;
            var root = hip;
            while (doc.Bones[root].Parent >= 0) root = doc.Bones[root].Parent;
            if (root != 0) return;
            if (toe < 0 || doc.Bones[toe].Parent != ankle) toe = ankle;
            float upper = V(doc.Bones[knee].RestPosition).Length(), lower = V(doc.Bones[ankle].RestPosition).Length();
            if (Math.Min(upper, lower) < 1e-4f) return;
            var sole = foot == BoneRole.FootL ? doc.Soles?.Left : doc.Soles?.Right;
            if (toe == ankle) sole = null;
            else if (sole is null && doc.Backend.StartsWith("GVHMR", StringComparison.Ordinal))
                sole = NeutralSole(lower, V(doc.Bones[toe].RestPosition));
            legs.Add(new(hip, knee, ankle, toe, upper + lower, Track(ankle), toe == ankle ? null : Track(toe), sole, new Sample[count]));
        }
        AddLeg(BoneRole.UpperLegL, BoneRole.LowerLegL, BoneRole.FootL, BoneRole.ToeL);
        AddLeg(BoneRole.UpperLegR, BoneRole.LowerLegR, BoneRole.FootR, BoneRole.ToeR);
        if (legs.Count == 0) return 0;

        var rig = SkeletonModel.Create(doc.Bones.ConvertAll(b => new BoneDefinition(b.Name,
            b.Parent < 0 ? null : doc.Bones[b.Parent].Name, new XForm(V(b.RestPosition), Q(b.RestRotation)))));
        var local = new XForm[rig.Count];
        var world = new XForm[rig.Count];
        void Pose(MotionFrame frame)
        {
            for (var j = 0; j < rig.Count; j++) local[j] = new XForm(V(frame.Positions[j]), Q(frame.Rotations[j]));
            FkUtil.ToWorld(local, rig, world);
        }

        var time = new double[count];
        var low = new float[count];
        for (var i = 0; i < count; i++)
        {
            var frame = doc.Frames[start + i];
            Pose(frame);
            time[i] = frame.Time;
            low[i] = float.PositiveInfinity;
            foreach (var leg in legs)
            {
                ref var s = ref leg.Samples[i];
                s.Ankle = world[leg.Ankle].Pos;
                s.Toe = world[leg.Toe].Pos;
                s.AnkleRotation = world[leg.Ankle].Rot;
                s.ToeRotation = world[leg.Toe].Rot;
                Measure(ref s, leg.Sole);
                low[i] = Math.Min(low[i], s.Height);
            }
        }

        // A slow apex can itself look still. Track a lower envelope that rises
        // only at drift speed, looking both ways so a landing protects a cut-in jump.
        var floorBound = new float[count];
        var driftSpeed = .1f * legs[0].Length;
        floorBound[0] = Math.Max(0, low[0]);
        for (var i = 1; i < count; i++)
            floorBound[i] = Math.Min(Math.Max(0, low[i]), floorBound[i - 1] + driftSpeed * (float)(time[i] - time[i - 1]));
        for (var i = count - 2; i >= 0; i--)
            floorBound[i] = Math.Min(floorBound[i], floorBound[i + 1] + driftSpeed * (float)(time[i + 1] - time[i]));

        var support = new bool[count];
        var planted = 0;
        foreach (var leg in legs)
        {
            Detect(leg, start, time, low, floorBound);
            Anchor(leg, time);
            for (var i = 0; i < count; i++)
            {
                ref var s = ref leg.Samples[i];
                if (!s.Planted) continue;
                support[i] = true;
                planted++;
                // The root takes care of the lower foot. Only the other leg needs to reach down.
                s.Shift.Y = low[i] - s.Height;
            }
            Ease(leg.Samples, time, horizontal: true);
            Ease(leg.Samples, time, horizontal: false);
        }

        // Interpolate floor drift, not root height, through flight. With no support
        // evidence leave the trajectory alone except for actual penetration.
        var previous = -1;
        for (var next = 0; next <= count; next++)
        {
            if (next < count && !support[next]) continue;
            if (next == previous + 1) { previous = next; continue; }
            // Blend an entire gap together, not each sample independently:
            // a height threshold part way up a jump causes a velocity spike.
            var gap = time[Math.Min(count - 1, next)] - time[Math.Max(previous, 0)];
            var follow = Smooth((gap - 1) / .4);
            var peak = 0f;
            for (var j = previous + 1; j < next; ++j)
                peak = Math.Max(peak, low[j] - floorBound[j]);
            var flight = Smooth((peak / legs[0].Length - .012f) / .024f);
            for (var i = previous + 1; i < next; i++)
            {
                var floor = previous < 0 ? (next == count ? 0 : low[next]) : next == count ? low[previous]
                    : float.Lerp(low[previous], low[next], Smooth((time[i] - time[previous]) / (time[next] - time[previous])));
                // With takeoff and landing close together the lower envelope
                // rises inside the jump. Keep that arc above the interpolated
                // floor. Only follow the envelope in prolonged tracking drift.
                if (previous >= 0 || next < count)
                {
                    var drift = float.Lerp(floor, Math.Max(floor, floorBound[i]), follow);
                    floor = float.Lerp(low[i], drift, flight);
                }
                low[i] = Math.Min(low[i], floor);
            }
            previous = next;
        }

        for (var i = 0; i < count; i++)
        {
            var frame = doc.Frames[start + i];
            var root = Vector3.Zero;
            var weight = 0f;
            var strongest = 0f;
            foreach (var leg in legs)
            {
                ref var s = ref leg.Samples[i];
                root += s.Shift;
                weight += s.Lock;
                strongest = Math.Max(strongest, s.Lock);
            }
            // Two feet fading together must not double the root's influence.
            // Average the unattenuated correction, then ease the pelvis once.
            root.Y = 0;
            var shared = weight > 0 ? root / weight : Vector3.Zero;
            root = shared * strongest;
            var solve = false;
            foreach (var leg in legs)
            {
                ref var s = ref leg.Samples[i];
                s.Shift -= shared * s.Lock;
                s.Shift.Y = Math.Max(s.Shift.Y, low[i] - s.Height);
                solve |= s.Shift.LengthSquared() > 1e-12f;
            }
            root.Y = -low[i];
            if (solve)
            {
                Pose(frame);
                // Reach both anchors by lowering the pelvis just enough, never stretching
                // a shin. Keep some of the original knee bend instead of snapping to straight.
                var lower = 0f;
                foreach (var leg in legs)
                {
                    var s = leg.Samples[i];
                    var hip = world[leg.Hip].Pos;
                    var knee = world[leg.Knee].Pos;
                    var reach = Vector3.Distance(hip, knee) + Vector3.Distance(knee, s.Ankle);
                    var limit = float.Lerp(Vector3.Distance(hip, s.Ankle), reach, .75f);
                    var d = hip - (s.Ankle + s.Shift);
                    var vertical = MathF.Sqrt(Math.Max(0, limit * limit - d.X * d.X - d.Z * d.Z));
                    lower = Math.Max(lower, Math.Min(.14f * leg.Length, d.Y - vertical));
                }
                root.Y -= lower;
                var clearance = float.PositiveInfinity;
                foreach (var leg in legs)
                {
                    var s = leg.Samples[i];
                    var shift = s.Shift + Vector3.UnitY * lower;
                    if (shift.LengthSquared() > 1e-12f)
                    {
                        var hip = world[leg.Hip].Pos;
                        var knee = world[leg.Knee].Pos;
                        var bend = Vector3.Cross(s.Ankle - hip, s.Toe - s.Ankle);
                        var ik = TwoBoneIk.Solve(hip, knee, s.Ankle, s.Ankle + shift, soften: 0, stableBendAxis: bend);
                        EffectorIk.ApplyWorldDeltas(local, rig, leg.Hip, leg.Knee, leg.Ankle,
                            ik.UpperWorldDelta, ik.LowerWorldDelta, world);
                        CaptureCleanup.SetRotation(frame.Rotations[leg.Hip], local[leg.Hip].Rot);
                        CaptureCleanup.SetRotation(frame.Rotations[leg.Knee], local[leg.Knee].Rot);
                        CaptureCleanup.SetRotation(frame.Rotations[leg.Ankle], local[leg.Ankle].Rot);
                        FkUtil.ToWorld(local, rig, world);
                    }
                    // EffectorIk preserves the ankle's world orientation, so the entire
                    // skinned sole translated by the same amount as the ankle.
                    clearance = Math.Min(clearance, s.Height + (world[leg.Ankle].Pos.Y - s.Ankle.Y));
                }
                // Even a reach-clamped solution must not put a joint through the plane.
                if (support[i] || clearance + root.Y < 0) root.Y = -clearance;
            }
            (V(frame.Positions[0]) + root).CopyTo(frame.Positions[0]);
        }
        return planted;
    }

    static void Detect(Leg leg, int start, double[] time, float[] low, float[] floorBound)
    {
        var samples = leg.Samples;
        var length = leg.Length;
        var begin = 0;
        var seeded = false;
        for (var i = 0; i <= samples.Length; i++)
        {
            if (i < samples.Length)
            {
                ref var s = ref samples[i];
                int a = Math.Max(0, i - 1), b = Math.Min(samples.Length - 1, i + 1);
                var distance = length * (float)(time[b] - time[a]);
                var ankle = leg.AnkleProbability?[start + i] ?? 0;
                var toe = leg.ToeProbability?[start + i] ?? 0;
                var marked = Math.Max(ankle, toe) >= .5f;
                var rise = s.Height - low[i];
                // Keep an established plant through a slow crouch when the two
                // feet diverge vertically but the sole stays in the same place.
                var stationary = marked && Vector3.DistanceSquared(
                    samples[a].Toe with { Y = 0 }, samples[b].Toe with { Y = 0 }) <= distance * distance * .01f;
                // A sustained, slow stance can drift upwards on one side during a
                // crouch. Follow it only if the same interval actually touches down.
                // When both feet rise together, release before the low foot is far
                // above takeoff. Otherwise a small hop loses its first and last arc.
                if (low[i] <= floorBound[i] + .04f * length
                    && (low[i] <= .015f * length || Math.Abs(low[b] - low[a]) <= distance * .2f)
                    && s.Height <= length * (marked ? .27f : .08f)
                    && rise <= length * (stationary ? .2f : marked ? .14f : .025f)
                    && Math.Abs(samples[b].Height - samples[a].Height) <= distance * (marked ? .4f : .32f))
                {
                    var toeStill = leg.Toe != leg.Ankle && Vector3.Distance(samples[a].Toe, samples[b].Toe) <= distance * (toe >= .5f ? .35f : .2f);
                    var heelStill = Vector3.Distance(samples[a].Ankle, samples[b].Ankle) <= distance * (ankle >= .5f ? .35f : .2f);
                    if (toeStill && (!heelStill || s.Toe.Y <= s.Ankle.Y)) s.Pivot = 1;
                    else if (heelStill) s.Pivot = -1;
                    seeded |= s.Height <= length * (marked ? .15f : .08f) && rise <= length * (marked ? .055f : .02f);
                    continue;
                }
            }
            if (seeded && i - begin >= 2)
                for (var j = begin; j < i; j++) samples[j].Planted = true;
            begin = i + 1;
            seeded = false;
        }
    }

    static void Anchor(Leg leg, double[] time)
    {
        var samples = leg.Samples;
        for (var i = 0; i < samples.Length;)
        {
            if (!samples[i].Planted || samples[i].Pivot == 0) { i++; continue; }
            var begin = i;
            while (i < samples.Length && samples[i].Planted && samples[i].Pivot == samples[begin].Pivot) i++;
            if (i - begin < 3 || time[i - 1] - time[begin] < .06) continue;
            // Follow one material point for the whole hold. Locking whichever skin
            // vertex happens to be lowest each frame would jump between sole edges.
            var vertex = samples[(begin + i) / 2].Lowest;
            var anchor = Vector3.Zero;
            for (var j = begin; j < i; j++) anchor += samples[j].Point(leg.Sole, vertex);
            anchor /= i - begin;
            // Slow deliberate glides can pass a velocity test. Reject the entire
            // excursion rather than stitching fixed-length locks into a staircase.
            var radius = .075f * leg.Length;
            var still = true;
            for (var j = begin; j < i; j++)
            {
                var d = anchor - samples[j].Point(leg.Sole, vertex);
                if (d.X * d.X + d.Z * d.Z > radius * radius) { still = false; break; }
            }
            if (!still) continue;
            for (var j = begin; j < i; j++)
            {
                samples[j].Shift = anchor - samples[j].Point(leg.Sole, vertex);
                samples[j].Shift.Y = 0;
                samples[j].Lock = 1;
            }
        }
    }

    // Ease the *correction*, never the moving joint toward the old plant. Adjacent
    // holds crossfade through a short gap instead of snapping from one to the next.
    static void Ease(Sample[] samples, double[] time, bool horizontal)
    {
        // A low-rate source still needs intermediate samples at a release.
        var fade = samples.Length > 1 ? Math.Max(.18, 3 * (time[^1] - time[0]) / (samples.Length - 1)) : .18;
        var previous = -1;
        for (var next = 0; next <= samples.Length; next++)
        {
            if (next < samples.Length && !(horizontal ? samples[next].Lock > 0 : samples[next].Planted)) continue;
            if (previous < 0 && next == samples.Length) return;
            var a = previous < 0 ? Vector3.Zero : samples[previous].Shift;
            var b = next == samples.Length ? Vector3.Zero : samples[next].Shift;
            var span = previous < 0 || next == samples.Length ? double.PositiveInfinity : time[next] - time[previous];
            var width = span < 2 * fade ? span : fade;
            for (var i = previous + 1; i < next; i++)
            {
                var left = previous < 0 ? 0 : Smooth(1 - (time[i] - time[previous]) / width);
                var right = next == samples.Length ? 0 : Smooth(1 - (time[next] - time[i]) / width);
                var shift = a * left + b * right;
                if (horizontal)
                {
                    samples[i].Shift.X = shift.X;
                    samples[i].Shift.Z = shift.Z;
                    samples[i].Lock = left + right;
                }
                else samples[i].Shift.Y = shift.Y;
            }
            previous = next;
        }
    }

    static float Smooth(double value)
    {
        var x = (float)Math.Clamp(value, 0, 1);
        return x * x * (3 - 2 * x);
    }
}
