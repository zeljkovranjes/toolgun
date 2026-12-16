using System.Buffers.Binary;
using System.Numerics;
using System.Text;
using HumanoidMocap.Core.Mapping;
using HumanoidMocap.Core.Maths;
using HumanoidMocap.Core.Motion;
using static HumanoidMocap.Core.Motion.MotionDocument;

static class Program
{
    static void Main()
    {
        Action[] tests = [IndependentCopies, Jitter, FastMotion, SpikesAndFlips, LegSnap,
            DoubtfulFrames, Dropouts, InvalidData, ModelDocUnitsAndTimes];
        foreach (var test in tests)
        {
            test();
            Console.WriteLine($"PASS {test.Method.Name}");
        }
    }

    static void Check(bool condition, string failure)
    {
        if (!condition) throw new Exception(failure);
    }

    static MotionDocument Clip(int count, bool leg = false)
    {
        var doc = new MotionDocument { SourceFps = 30, Space = MotionSpace.WorldRelative };
        void Bone(BoneRole role, int parent, Vector3 offset) => doc.Bones.Add(new()
        {
            Name = role.ToString(), Role = role, Parent = parent, RestPosition = A(offset)
        });
        Bone(BoneRole.Hips, -1, Vector3.UnitY);
        if (leg)
        {
            Bone(BoneRole.UpperLegR, 0, .1f * Vector3.UnitX);
            Bone(BoneRole.LowerLegR, 1, -.45f * Vector3.UnitY);
            Bone(BoneRole.FootR, 2, -.45f * Vector3.UnitY);
            Bone(BoneRole.ToeR, 3, .2f * Vector3.UnitZ);
        }
        else Bone(BoneRole.Spine0, 0, .2f * Vector3.UnitY);
        for (var i = 0; i < count; i++)
            doc.Frames.Add(new()
            {
                Time = i / 30d,
                Positions = doc.Bones.Select(b => A(V(b.RestPosition))).ToArray(),
                Rotations = doc.Bones.Select(_ => A(Quaternion.Identity)).ToArray(),
                Evidence = Enumerable.Repeat(JointEvidence.Reconstructed, doc.Bones.Count).ToArray()
            });
        return doc;
    }

    static Quaternion Turn(float degrees) => Quaternion.CreateFromAxisAngle(Vector3.UnitX, degrees * MathF.PI / 180);
    static float Angle(MotionDocument doc, int f, int bone, Quaternion? reference = null) =>
        MathQ.AngleBetween(Q(doc.Frames[f].Rotations[bone]), reference ?? Quaternion.Identity) * 180 / MathF.PI;
    static float Step(MotionDocument doc, int f, int bone) => Angle(doc, f, bone, Q(doc.Frames[f - 1].Rotations[bone]));

    static void IndependentCopies()
    {
        var raw = Clip(9);
        raw.Frames[4].Positions[0][2] = 1;
        raw.Cameras.Add(new() { Intrinsics = [800, 0, 320], Frames = [raw.Frames[0]] });
        raw.StationaryJoints.Add(new() { Bone = "Hips", Source = "pressure", Probability = new float[9] });
        raw.Corrections.Add(new() { Settings = new() { ["offset"] = .5f } });
        var original = raw.ToJson();
        foreach (var strength in new[] { 0f, 1f })
        {
            var copy = CaptureCleanup.Process(raw, strength);
            if (strength == 0) Check(copy.ToJson() == original, "Zero strength changed the capture");
            copy.Frames[0].Rotations[1][0] = 1;
            copy.Bones[0].RestPosition[1] = 2;
            copy.Cameras[0].Intrinsics![0] = 0;
            copy.Cameras[0].Frames[0].Evidence[0] = JointEvidence.Unobserved;
            copy.StationaryJoints[0].Probability[1] = 1;
            copy.Corrections[0].Settings.Clear();
            Check(raw.ToJson() == original, "A returned channel or metadata object aliases the input");
        }
    }

    static void Jitter()
    {
        var raw = Clip(61);
        for (var f = 0; f < raw.Frames.Count; f++)
        {
            var sign = (f % 2 == 0 ? 1 : -1);
            raw.Frames[f].Rotations[1] = A(Quaternion.Multiply(Turn(sign * 2), sign));
            raw.Frames[f].Positions[0][0] = f * .02f + sign * .003f;
        }
        var half = CaptureCleanup.Process(raw, .5f);
        var full = CaptureCleanup.Process(raw, 1);
        for (var f = 15; f <= 45; f++)
        {
            Check(Angle(full, f, 1) < .2f, "Alternating spine jitter survived cleanup");
            Check(Angle(half, f, 1) is > .8f and < 1.2f, "Partial strength did not blend corrections");
            Check(Math.Abs(full.Frames[f].Positions[0][0] - f * .02f) < .0005f, "Travel lagged or kept depth jitter");
        }
    }

    static void FastMotion()
    {
        var raw = Clip(41);
        foreach (var speed in new[] { 40, 60 })
        {
            for (var i = 0; i < raw.Frames.Count; i++) raw.Frames[i].Rotations[0] = A(Turn(i * speed));
            var spin = CaptureCleanup.Process(raw, 1);
            for (var i = 5; i < 36; i++) Check(Angle(spin, i, 0, Turn(i * speed)) < 1, "Steady rapid spin was softened or reversed");
        }

        var kick = Clip(25, leg: true);
        for (var i = 0; i < kick.Frames.Count; i++) kick.Frames[i].Rotations[1] = A(Turn(25 * Math.Clamp(i - 8, 0, 6)));
        var cleaned = CaptureCleanup.Process(kick, 1);
        Check(Step(cleaned, 11, 1) > 20 && Angle(cleaned, 16, 1) > 135, "A deliberate fast kick lost its speed or range");
    }

    static void SpikesAndFlips()
    {
        var raw = Clip(45);
        raw.Frames[9].Rotations[0] = A(Turn(163));
        raw.Frames[10].Rotations[1] = A(Turn(70));
        raw.Frames[13].Positions[0][2] = raw.Frames[14].Positions[0][2] = 1.4f;
        for (var f = 25; f < raw.Frames.Count; f++) raw.Frames[f].Rotations[0] = A(Turn(140));
        var result = CaptureCleanup.Process(raw, 1);
        Check(Angle(result, 9, 0) < 1 && Angle(result, 10, 1) < 1, "Single-frame pose flip leaked into the filter");
        Check(result.Frames.All(f => Math.Abs(f.Positions[0][2]) < .01f), "Two-frame root excursion survived");
        Check(Enumerable.Range(20, 15).Max(f => Step(result, f, 0)) < 35 && Angle(result, 38, 0, Turn(140)) < 2,
            "Persistent flip was neither spread smoothly nor settled on the new orientation");

        var track = new Quaternion[25]; Array.Fill(track, Quaternion.Identity); track[12] = Turn(20);
        CaptureDespike.Apply(track);
        Check(MathQ.AngleBetween(track[12], Quaternion.Identity) < 7 * MathF.PI / 180, "Cubic despike left a knee snap");
    }

    static void LegSnap()
    {
        // Right side only: contact channels must not be indexed as if this were the left leg.
        var doc = Clip(32, leg: true);
        for (var i = 15; i < doc.Frames.Count; i++) doc.Frames[i].Rotations[2] = A(Turn(52));
        CaptureLegSnaps.Apply(doc, 30, 0, doc.Frames.Count);
        Check(Enumerable.Range(1, 31).Max(i => Step(doc, i, 2)) <= 12.1f, "One-frame shin snap was not redistributed");
        Check(Angle(doc, 25, 2, Turn(52)) < .1f, "Leg correction discarded the new pose");
    }

    static void DoubtfulFrames()
    {
        var raw = Clip(6);
        double[] times = [0, .03, .07, .09, .13, .17];
        for (var i = 0; i < times.Length; i++)
        {
            var frame = raw.Frames[i];
            frame.Time = times[i];
            var blurred = i is 2 or 3;
            frame.Confidence = [blurred ? .15f : .9f, null];
            frame.Positions[0][0] = blurred ? 3 : (float)frame.Time;
            frame.Rotations[1] = A(Turn(blurred ? 170 : (float)frame.Time * 100));
        }
        var result = CaptureCleanup.Process(raw, 1);
        for (var i = 2; i <= 3; i++)
        {
            Check(Math.Abs(result.Frames[i].Positions[0][0] - times[i]) < .0001, "Gap ignored irregular timestamps");
            Check(Angle(result, i, 1, Turn((float)times[i] * 100)) < .1f, "Doubtful root did not invalidate the body pose");
            Check(result.Frames[i].Evidence[1] == JointEvidence.InferredGap, "Inferred pose is marked as observed");
        }
    }

    static void Dropouts()
    {
        var raw = Clip(36);
        foreach (var i in new[] { 0, 6, 7, 35 }.Concat(Enumerable.Range(14, 12)))
        {
            raw.Frames[i].Evidence[1] = JointEvidence.Unobserved;
            raw.Frames[i].Rotations[1] = A(Turn(90));
        }
        var result = CaptureCleanup.Process(raw, 1);
        Check(Angle(result, 6, 1) < .1f && result.Frames[7].Evidence[1] == JointEvidence.InferredGap,
            "Bounded joint dropout was not repaired");
        foreach (var i in new[] { 0, 18, 35 })
            Check(result.Frames[i].Evidence[1] == JointEvidence.Unobserved && Angle(result, i, 1, Turn(90)) < .1f,
                "Unbounded or prolonged loss was invented");
        Check(Angle(result, 13, 1) < .1f && Angle(result, 26, 1) < .1f, "Long dropout contaminated visible frames");
    }

    static void InvalidData()
    {
        var doc = Clip(3);
        foreach (var value in new[] { float.NaN, -.1f, 1.1f })
        {
            try { CaptureCleanup.Process(doc, value); }
            catch (ArgumentOutOfRangeException) { continue; }
            throw new Exception("Invalid strength was accepted");
        }
        doc.Frames[1].Rotations[0][0] = float.NaN;
        try { CaptureCleanup.Process(doc, 0); }
        catch (FormatException) { return; }
        throw new Exception("Zero-strength bypass accepted invalid motion");
    }

    static void ModelDocUnitsAndTimes()
    {
        var doc = Clip(3);
        doc.Frames[0].Time = 2; doc.Frames[1].Time = 2.125; doc.Frames[2].Time = 2.5;
        doc.Frames[1].Positions[0][0] = 1;
        var bytes = MotionFbxExport.WriteForModelDoc(MotionDocument.Parse(Encoding.UTF8.GetBytes(doc.ToJson())));
        // FBX 7400: node name, array type, count, encoding, byte length, uncompressed data.
        ReadOnlySpan<byte> FirstArray(ReadOnlySpan<byte> name, byte type)
        {
            var at = bytes.AsSpan().IndexOf(name);
            Check(at >= 0, "Missing FBX animation curve");
            var header = bytes.AsSpan(at + name.Length);
            Check(header[0] == type && BinaryPrimitives.ReadInt32LittleEndian(header[1..]) == 3 &&
                BinaryPrimitives.ReadInt32LittleEndian(header[5..]) == 0, "Unexpected FBX sample count or encoding");
            return header[13..];
        }
        var times = FirstArray("KeyTime"u8, (byte)'l');
        Check(BinaryPrimitives.ReadInt64LittleEndian(times) == 0 && BinaryPrimitives.ReadInt64LittleEndian(times[8..]) == 5_773_269_750L
            && BinaryPrimitives.ReadInt64LittleEndian(times[16..]) == 23_093_079_000L, "FBX resampled the capture timestamps");
        var values = FirstArray("KeyValueFloat"u8, (byte)'f');
        Check(Math.Abs(BinaryPrimitives.ReadSingleLittleEndian(values[4..]) - 39.37f) < .001f, "ModelDoc root translation is not in inches");
    }
}
