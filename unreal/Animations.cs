// Animation sequences sampled per frame per skeleton bone: an editor
// package's keys from its sequencer data model (the FK control rig's
// channels, one per bone: translation, Euler rotation in degrees, scale, in
// the bone's parent space), a cooked one's through CUE4Parse's decoder
// (ACL and Unreal's own codecs). Bones without keys keep the reference pose.
// The skeleton's preview mesh is exported with it, the model it plays on.
using System.Text.Json;
using CUE4Parse.UE4.Assets.Exports;
using CUE4Parse.UE4.Assets.Exports.Animation;
using CUE4Parse.UE4.Assets.Objects;
using CUE4Parse.UE4.Objects.Core.Math;
using CUE4Parse.UE4.Objects.MovieScene;
using CUE4Parse.UE4.Objects.UObject;
using CUE4Parse_Conversion.Animations;

namespace Toolgun.Unreal;

public static class Animations
{
    public static void Write(Session s, CUE4Parse.UE4.Assets.IPackage package, UAnimSequence seq, Report r)
    {
        var path = Paths.Package(seq.GetPathName());
        if (seq.Skeleton == null || !seq.Skeleton.TryLoad<USkeleton>(out var skeleton))
            throw new UserError("its skeleton could not be read");
        var reference = skeleton.ReferenceSkeleton;
        var n = reference.FinalRefBoneInfo.Length;
        var refPose = reference.FinalRefBonePose;
        float fps;
        int frames;
        float[] positions, rotations, scales;
        var source = "cooked";
        var section = s.Source.Cooked ? null : FindControlSection(package);
        if (section != null)
        {
            source = "control rig";
            var rate = seq.GetOrDefault<FStructFallback?>("TargetFrameRate");
            fps = rate != null ? rate.GetOrDefault<int>("Numerator") / (float) Math.Max(1, rate.GetOrDefault("Denominator", 1)) : 30;
            if (fps <= 0)
                fps = 30;
            frames = Math.Max(1, (int) MathF.Round(seq.SequenceLength * fps) + 1);
            (positions, rotations, scales) = SampleControls(section, reference, refPose, frames, fps, r);
        }
        else
        {
            var set = skeleton.ConvertAnims(seq);
            if (set.Sequences.Count == 0)
                throw new InvalidDataException("the sequence has no tracks");
            var cs = set.Sequences[0];
            frames = Math.Max(1, cs.NumFrames);
            fps = cs.FramesPerSecond > 0 ? cs.FramesPerSecond : 30;
            if (cs.IsAdditive)
                r.Warnings.Add("an additive animation: its keys are offsets, written as they are");
            positions = new float[frames * n * 3];
            rotations = new float[frames * n * 4];
            scales = new float[frames * n * 3];
            for (var f = 0; f < frames; f++)
            {
                for (var b = 0; b < n; b++)
                {
                    var q = refPose[b].Rotation;
                    var p = refPose[b].Translation;
                    var sc = refPose[b].Scale3D;
                    if (b < cs.Tracks.Count)
                        cs.Tracks[b].GetBoneTransform(f, frames, ref q, ref p, ref sc);
                    Put(positions, rotations, scales, (f * n + b), p, q, sc);
                }
            }
        }

        var json = s.OutPath(path, ".anim.json");
        var bin = s.OutPath(path, ".anim.bin");
        using (var blob = new Blob(bin))
        using (var stream = File.Create(json))
        using (var w = new Utf8JsonWriter(stream, new JsonWriterOptions { Indented = true }))
        {
            w.WriteStartObject();
            w.WriteString("name", seq.Name);
            w.WriteString("path", path);
            w.WriteString("source", source);
            w.WriteString("skeleton", Paths.Package(skeleton.GetPathName()));
            w.WriteNumber("fps", fps);
            w.WriteNumber("frames", frames);
            w.WriteBoolean("additive", Props.Enum(seq, "AdditiveAnimType", "AAT_None") != "AAT_None");
            w.WriteString("root_motion", seq.GetOrDefault<bool>("bEnableRootMotion") ? "enabled" : "none");
            w.WriteStartArray("bones");
            for (var b = 0; b < n; b++)
            {
                var info = reference.FinalRefBoneInfo[b];
                var t = refPose[b];
                w.WriteStartObject();
                w.WriteString("name", info.Name.Text);
                w.WriteNumber("parent", info.ParentIndex);
                w.Floats("position", t.Translation.X, t.Translation.Y, t.Translation.Z);
                w.Floats("rotation", t.Rotation.X, t.Rotation.Y, t.Rotation.Z, t.Rotation.W);
                w.Floats("scale", t.Scale3D.X, t.Scale3D.Y, t.Scale3D.Z);
                w.WriteEndObject();
            }
            w.WriteEndArray();
            w.WriteString("bin", Path.GetFileName(bin));
            w.Range("position", blob.Add<float>(positions));
            w.Range("rotation", blob.Add<float>(rotations));
            w.Range("scale", blob.Add<float>(scales));
            w.WriteEndObject();
        }
        r.Files.Add(Path.GetRelativePath(s.Options.Out, json).Replace('\\', '/'));
        r.Files.Add(Path.GetRelativePath(s.Options.Out, bin).Replace('\\', '/'));

        // The model it plays on: the skeleton's preview mesh, else (toolgun
        // picks it) a skeletal mesh imported with it on the same skeleton.
        r.Uses.Add(Paths.Package(skeleton.GetPathName()));
        var preview = skeleton.GetOrDefault<FSoftObjectPath>("PreviewSkeletalMesh");
        var previewPath = preview.AssetPathName.Text;
        if (!string.IsNullOrEmpty(previewPath) && previewPath != "None")
        {
            var mesh = Paths.Package(previewPath);
            r.Uses.Add(mesh);
            s.Enqueue(mesh);
        }
    }

    static void Put(float[] positions, float[] rotations, float[] scales, int i, FVector p, FQuat q, FVector sc)
    {
        q.Normalize();
        positions[i * 3] = p.X;
        positions[i * 3 + 1] = p.Y;
        positions[i * 3 + 2] = p.Z;
        rotations[i * 4] = q.X;
        rotations[i * 4 + 1] = q.Y;
        rotations[i * 4 + 2] = q.Z;
        rotations[i * 4 + 3] = q.W;
        scales[i * 3] = sc.X;
        scales[i * 3 + 1] = sc.Y;
        scales[i * 3 + 2] = sc.Z;
    }

    static UObject? FindControlSection(CUE4Parse.UE4.Assets.IPackage package)
    {
        foreach (var lazy in package.ExportsLazy)
        {
            try
            {
                var e = lazy.Value;
                if (e.ExportType == "MovieSceneControlRigParameterSection")
                    return e;
            }
            catch (Exception)
            {
            }
        }
        return null;
    }

    // A float channel's value at a frame (in its tick resolution's frames):
    // keys held before the first and after the last, linear between (the
    // data model keys every frame), constant keys held.
    static float Evaluate(FMovieSceneChannel<float> c, float frame, float fallback)
    {
        var times = c.Times;
        var values = c.Values;
        if (times == null || values == null || times.Length == 0 || values.Length == 0)
            return c.bHasDefaultValue ? c.DefaultValue : fallback;
        if (frame <= times[0].Value)
            return values[0].Value;
        var last = Math.Min(times.Length, values.Length) - 1;
        if (frame >= times[last].Value)
            return values[last].Value;
        var lo = 0;
        var hi = last;
        while (hi - lo > 1)
        {
            var mid = (lo + hi) / 2;
            if (times[mid].Value <= frame)
                lo = mid;
            else
                hi = mid;
        }
        var a = values[lo];
        if (a.InterpMode == CUE4Parse.UE4.Objects.Engine.Curves.ERichCurveInterpMode.RCIM_Constant)
            return a.Value;
        var t = (frame - times[lo].Value) / Math.Max(1, times[hi].Value - times[lo].Value);
        return a.Value + (values[hi].Value - a.Value) * t;
    }

    static (float[], float[], float[]) SampleControls(UObject section, FReferenceSkeleton reference, FTransform[] refPose, int frames, float fps, Report r)
    {
        var n = reference.FinalRefBoneInfo.Length;
        var positions = new float[frames * n * 3];
        var rotations = new float[frames * n * 4];
        var scales = new float[frames * n * 3];
        // Each bone's nine channels, by property name and array index.
        var channels = new FMovieSceneChannel<float>?[n, 9];
        var tick = fps;
        var found = 0;
        foreach (var entry in section.GetOrDefault<FStructFallback[]>("TransformParameterNamesAndCurves", []))
        {
            var name = entry.GetOrDefault<FName>("ParameterName").Text;
            if (name.EndsWith("_CONTROL"))
                name = name[..^"_CONTROL".Length];
            if (!reference.FinalNameToIndexMap.TryGetValue(name, out var bone))
                continue;
            found++;
            foreach (var tag in entry.Properties)
            {
                var group = tag.Name.Text switch
                {
                    "Translation" => 0,
                    "Rotation" => 3,
                    "Scale" => 6,
                    _ => -1,
                };
                if (group < 0 || tag.Tag?.GenericValue is not FScriptStruct { StructType: FMovieSceneChannel<float> channel })
                    continue;
                channels[bone, group + Math.Clamp(tag.ArrayIndex, 0, 2)] = channel;
                if (channel.TickResolution.Numerator > 0)
                    tick = channel.TickResolution.Numerator / (float) Math.Max(1, channel.TickResolution.Denominator);
            }
        }
        if (found == 0)
            throw new InvalidDataException("the sequence's data model has no bone controls");
        for (var f = 0; f < frames; f++)
        {
            var at = f * tick / fps;
            for (var b = 0; b < n; b++)
            {
                var t = refPose[b];
                FVector p = t.Translation, sc = t.Scale3D;
                var q = t.Rotation;
                if (channels[b, 0] != null || channels[b, 3] != null)
                {
                    float V(int k, float fallback) => channels[b, k] is { } c ? Evaluate(c, at, fallback) : fallback;
                    var euler = q.Rotator();
                    p = new FVector(V(0, p.X), V(1, p.Y), V(2, p.Z));
                    // Rotation channels hold an FVector Euler: roll (X), pitch (Y), yaw (Z).
                    var rot = new FRotator(V(4, euler.Pitch), V(5, euler.Yaw), V(3, euler.Roll));
                    q = rot.Quaternion();
                    sc = new FVector(V(6, sc.X), V(7, sc.Y), V(8, sc.Z));
                }
                Put(positions, rotations, scales, f * n + b, p, q, sc);
            }
        }
        return (positions, rotations, scales);
    }
}
