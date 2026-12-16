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

/// <summary>Ease hanging hands out of the estimated lower torso. Only the shoulder
/// swings; the elbow bend, hand world orientation and finger articulation stay intact.</summary>
internal static class CaptureHandClearance
{
    sealed record Arm(int Shoulder, int Elbow, int Hand, Vector3 Palm, Swing[] Swings);
    record struct Swing(Vector3 Axis, float Angle);

    internal static int Apply(MotionDocument doc)
    {
        int Find(BoneRole role) => doc.Bones.FindIndex(b => b.Role == role);
        int hips = Find(BoneRole.Hips), left = Find(BoneRole.UpperArmL), right = Find(BoneRole.UpperArmR);
        if (hips < 0 || left < 0 || right < 0) return 0;
        int thighL = Find(BoneRole.UpperLegL), thighR = Find(BoneRole.UpperLegR);
        var frames = doc.Frames;
        var arms = new List<Arm>(2);
        void AddArm(int shoulder, BoneRole lower, BoneRole wrist, BoneRole middle)
        {
            int elbow = Find(lower), hand = Find(wrist), finger = Find(middle);
            if (elbow < 0 || hand < 0 || doc.Bones[elbow].Parent != shoulder || doc.Bones[hand].Parent != elbow) return;
            // A body-only capture ends at the wrist. In the rest pose the palm continues the forearm.
            var palm = finger >= 0 && doc.Bones[finger].Parent == hand ? V(doc.Bones[finger].RestPosition)
                : Vector3.Transform(.3f * V(doc.Bones[hand].RestPosition), Quaternion.Conjugate(Q(doc.Bones[hand].RestRotation)));
            arms.Add(new(shoulder, elbow, hand, palm, new Swing[frames.Count]));
        }
        AddArm(left, BoneRole.LowerArmL, BoneRole.HandL, BoneRole.MiddleProxL);
        AddArm(right, BoneRole.LowerArmR, BoneRole.HandR, BoneRole.MiddleProxR);
        if (arms.Count == 0) return 0;

        var rig = SkeletonModel.Create(doc.Bones.ConvertAll(b => new BoneDefinition(b.Name,
            b.Parent < 0 ? null : doc.Bones[b.Parent].Name, new XForm(V(b.RestPosition), Q(b.RestRotation)))));
        var span = .5f * Vector3.Distance(rig.RestWorld[left].Pos, rig.RestWorld[right].Pos);
        if (span < 1e-4f) return 0;
        var local = new XForm[rig.Count];
        var world = new XForm[rig.Count];
        void Load(MotionFrame frame)
        {
            for (var j = 0; j < rig.Count; j++) local[j] = new XForm(V(frame.Positions[j]), Q(frame.Rotations[j]));
        }
        for (var i = 0; i < frames.Count; i++)
        {
            var f = frames[i];
            Load(f);
            FkUtil.ToWorld(local, rig, world);
            var origin = world[hips].Pos;
            var up = .5f * (world[left].Pos + world[right].Pos) - origin;
            if (up.LengthSquared() < 1e-8f) continue;
            up = Vector3.Normalize(up);
            // Follow the pelvis through turns, not the camera axes or the twist of the shoulders.
            var across = thighL >= 0 && thighR >= 0 ? world[thighL].Pos - world[thighR].Pos : world[left].Pos - world[right].Pos;
            across -= up * Vector3.Dot(across, up);
            if (across.LengthSquared() < 1e-8f) continue;
            across = Vector3.Normalize(across);
            foreach (var arm in arms)
            {
                if (!Free(doc, f, arm.Hand)) continue;
                var side = arm.Shoulder == left ? across : -across;
                arm.Swings[i] = Measure(world[arm.Shoulder].Pos, world[arm.Elbow].Pos, world[arm.Hand], arm.Palm,
                    origin, up, side, span);
            }
        }

        var adjusted = 0;
        foreach (var arm in arms)
        {
            // Limit the *correction* in both time directions, never the captured motion.
            // A zero request (including a contact or dropout) stays exactly zero.
            var swings = arm.Swings;
            void Ease(int i, int neighbour)
            {
                var dt = (float)Math.Abs(frames[i].Time - frames[neighbour].Time);
                swings[i].Angle = Math.Min(swings[i].Angle, swings[neighbour].Angle + .8f * dt);
            }
            for (var i = 1; i < frames.Count; i++) Ease(i, i - 1);
            for (var i = frames.Count - 2; i >= 0; i--) Ease(i, i + 1);
            for (var i = 0; i < frames.Count; i++)
            {
                var swing = swings[i];
                if (swing.Angle < 1e-4f) continue;
                var f = frames[i];
                Load(f);
                // Equal world deltas keep even a straight arm stable (no elbow pole to infer).
                var delta = Quaternion.CreateFromAxisAngle(swing.Axis, swing.Angle);
                EffectorIk.ApplyWorldDeltas(local, rig, arm.Shoulder, arm.Elbow, arm.Hand, delta, delta, world);
                CaptureCleanup.SetRotation(f.Rotations[arm.Shoulder], local[arm.Shoulder].Rot);
                CaptureCleanup.SetRotation(f.Rotations[arm.Hand], local[arm.Hand].Rot);
                adjusted++;
            }
        }
        return adjusted;
    }

    static bool Free(MotionDocument doc, MotionFrame frame, int hand)
    {
        for (var j = hand; j >= 0; j = doc.Bones[j].Parent)
            if (frame.Evidence[j] is JointEvidence.Unobserved or JointEvidence.Authored ||
                frame.Confidence?[j] is < CaptureCleanup.DoubtfulConfidence) return false;
        foreach (var c in doc.Contacts)
            if (c.Review != ContactReview.Disabled && c.Bone == doc.Bones[hand].Name && frame.Time >= c.Start && frame.Time <= c.End)
                return false;
        return true;
    }

    static Swing Measure(Vector3 shoulder, Vector3 elbow, XForm hand, Vector3 palm,
        Vector3 origin, Vector3 up, Vector3 side, float span)
    {
        static float Ramp(float x) => Math.Clamp(x, 0, 1);
        var wrist = hand.Pos - origin;
        var forearm = elbow - hand.Pos;
        var reach = hand.Pos - shoulder;
        var palmOffset = hand.TransformVector(palm);
        // Only a low, extended arm on its own side. Fade out toward the centre,
        // a bent elbow, or palms turned inward to meet in front of the body.
        var weight = Ramp((Vector3.Dot(wrist, side) / span - .3f) / .3f)
            * Ramp((Vector3.Dot(elbow - origin, side) / span - .5f) / .3f)
            * Ramp((Vector3.Dot(forearm, up) - .6f * forearm.Length()) / (.3f * span))
            * Ramp(-Vector3.Dot(reach, up) / span - 1.4f)
            * Ramp(-Vector3.Dot(palmOffset, up) / (.25f * span))
            * Ramp(1.5f - Math.Abs(Vector3.Dot(wrist, up)) / span);
        if (weight <= 0) return default;

        // As in WristPictureFit, use an oval in half-shoulder spans including
        // hand thickness. Widen it from the waist to cover hips and upper thighs.
        var forward = Vector3.Cross(side, up);
        float Penetration(Vector3 point)
        {
            var z = Vector3.Dot(point, forward) / (.73f * span);
            var width = .88f + .18f * Ramp(1 - Vector3.Dot(point, up) / span);
            return width * span * MathF.Sqrt(Math.Max(0, 1 - z * z)) - Vector3.Dot(point, side);
        }
        var shift = Math.Max(Penetration(wrist), Penetration(wrist + palmOffset));
        if (shift <= 0) return default;
        var target = reach + side * (weight * Math.Min(shift, .45f * span));
        return new(Vector3.Normalize(Vector3.Cross(reach, side)), MathQ.AngleBetween(reach, target));
    }
}
