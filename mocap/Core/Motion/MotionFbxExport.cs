using System;
using System.Linq;
using HumanoidMocap.Core.Formats.Fbx;
using HumanoidMocap.Core.Maths;
using HumanoidMocap.Core.Skeleton;
using SkeletonModel = HumanoidMocap.Core.Skeleton.Skeleton;

namespace HumanoidMocap.Core.Motion;

public static class MotionFbxExport
{
    /// <summary>Y-up FBX in engine inches for ModelDoc import at scale one. The source
    /// timestamps, including an irregular frame cadence, are not resampled.</summary>
    public static byte[] WriteForModelDoc(MotionDocument motion)
    {
        motion.Validate();
        if ((long)motion.Bones.Count * motion.Frames.Count > FbxAnimationWriter.MaximumTransformSamples)
            throw new ArgumentException("Animation exceeds the export budget. Select a shorter range.");
        if (motion.Objects.Any(p => p.Space != motion.Space))
            throw new InvalidOperationException("Align object tracks to the capture coordinate space before exporting.");

        // Bake Retargeter's ScaleAndMirror centimetre-to-engine conversion directly
        // into the bind pose and all translations. UnitScaleFactor alone isn't enough.
        const float units = 100f * .3937f;
        var skeleton = SkeletonModel.Create(motion.Bones.ConvertAll(b => new BoneDefinition(b.Name,
            b.Parent < 0 ? null : motion.Bones[b.Parent].Name,
            new XForm(MotionDocument.V(b.RestPosition) * units, MotionDocument.Q(b.RestRotation)))));
        // Validate requires parent-first order, which Skeleton.Create preserves.
        var times = new double[motion.Frames.Count];
        var frames = new XForm[times.Length][];
        for (var f = 0; f < times.Length; f++)
        {
            var source = motion.Frames[f];
            times[f] = source.Time;
            frames[f] = new XForm[skeleton.Count];
            for (var j = 0; j < skeleton.Count; j++)
                frames[f][j] = new XForm(MotionDocument.V(source.Positions[j]) * units, MotionDocument.Q(source.Rotations[j]));
        }
        var combined = motion.Objects.Count == 0
            ? new PropAnimation(skeleton, frames)
            : PropAnimation.Append(skeleton, frames, times, new PropContactMotion(motion), units);
        return FbxAnimationWriter.Write(combined.Skeleton, motion.Name, combined.Frames, times,
            motion.SourceFps, 1, 2.54, motion.Space.ToString());
    }
}
