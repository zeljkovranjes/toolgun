using System.Buffers.Binary;
using System.Numerics;
using System.Text;
using HumanoidMocap.Core;
using HumanoidMocap.Core.Mapping;
using HumanoidMocap.Core.Maths;
using HumanoidMocap.Core.Motion;
using static HumanoidMocap.Core.Motion.MotionDocument;

static class Program
{
    static void Main()
    {
        Action[] tests = [IndependentCopies, Jitter, FastMotion, SpikesAndFlips, LegSnap,
            DoubleSupport, SkinGround, FloorAndGlide, DriftingFloor, LiftedFoot, Jump, PlantTransitions, GroundBypass,
            HangingHands, HandInteractions, DoubtfulFrames, Dropouts, InvalidData, ModelDocUnitsAndTimes, ProviderSelection];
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

    static void ProviderSelection()
    {
        var dml = new ProviderSample(20, [1f, -1f]);
        Check(new ProviderSample(19, [1.001f, -.999f]).PreferOver(dml), "Rejected an accurate 5% win");
        foreach (double ms in new[] { 19.1, 20, 21, 0, -1, double.NaN, double.PositiveInfinity })
            Check(!new ProviderSample(ms, dml.Prediction).PreferOver(dml), "Invalid or inconclusive timing selected CUDA");
        foreach (float[] output in new float[][] { [], [1], [0, 0], [1, 1], [float.NaN, -1], [1, float.PositiveInfinity], [1.02f, -1] })
            Check(!new ProviderSample(10, output).PreferOver(dml), "Incorrect prediction selected CUDA");
        Check(!new ProviderSample(1, [0]).PreferOver(new(2, [0])), "Empty signal selected CUDA");
    }

    static MotionDocument Clip(int count, bool leg = false, bool both = false)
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
            if (both)
            {
                Bone(BoneRole.UpperLegL, 0, -.1f * Vector3.UnitX);
                Bone(BoneRole.LowerLegL, 5, -.45f * Vector3.UnitY);
                Bone(BoneRole.FootL, 6, -.45f * Vector3.UnitY);
                Bone(BoneRole.ToeL, 7, .2f * Vector3.UnitZ);
            }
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

    static MotionDocument Stance(int count)
    {
        var doc = Clip(count, leg: true, both: true);
        foreach (var j in new[] { 3, 4, 7, 8 })
            doc.StationaryJoints.Add(new() { Bone = doc.Bones[j].Name, Source = "pressure", Probability = Enumerable.Repeat(.95f, count).ToArray() });
        foreach (var f in doc.Frames)
        {
            f.Positions[0][1] = .97f;
            f.Positions[4][1] = f.Positions[8][1] = -.05f;
        }
        return doc;
    }

    // Measure the exported locals independently, including foot pitch and toe flexion.
    static Vector3 World(MotionDocument doc, int frame, int joint, Vector3 point = default)
    {
        var f = doc.Frames[frame];
        for (var j = joint; j >= 0; j = doc.Bones[j].Parent)
            point = V(f.Positions[j]) + Vector3.Transform(point, Q(f.Rotations[j]));
        return point;
    }

    static void DoubleSupport()
    {
        var raw = Stance(45);
        for (var i = 0; i < raw.Frames.Count; i++)
        {
            var f = raw.Frames[i];
            f.Positions[0][0] = i * .001f;
            f.Positions[0][1] += .007f * MathF.Sin(i * .2f);
            // Different knee angles put the two soles at different heights. The
            // left ankle also drifts independently: moving only the root cannot fix this.
            f.Rotations[1] = f.Rotations[3] = A(Turn(-9));
            f.Rotations[2] = A(Turn(18));
            f.Rotations[5] = A(Turn(-14 + i * .04f));
            f.Rotations[6] = A(Turn(28));
            f.Rotations[7] = A(Turn(-14 - i * .04f));
        }
        var result = CaptureCleanup.Process(raw, 1);
        foreach (var toe in new[] { 4, 8 })
        {
            var anchor = World(result, 0, toe);
            for (var i = 0; i < result.Frames.Count; i++)
            {
                var p = World(result, i, toe);
                Check(Math.Abs(p.Y) < .0002f && Vector3.Distance(p, anchor) < .0003f, "A planted toe floated or skated in double support");
                Check(Math.Abs(Vector3.Distance(World(result, i, toe - 2), World(result, i, toe - 1)) - .45f) < .0001f, "Grounding stretched a shin");
                if (i > 0) Check(Step(result, i, toe - 2) < 2, "Steady dual support introduced knee jitter");
            }
        }
    }

    static void SkinGround()
    {
        var raw = Stance(21);
        var heel = new Vector3(0, -.06f, -.04f);
        var front = new Vector3(0, -.035f, .04f);
        var sole = new CaptureSole([heel, .25f * heel], [Vector3.Zero, .75f * front], [0, .75f]);
        raw.Soles = new(sole, sole);
        foreach (var f in raw.Frames)
        {
            f.Rotations[3] = f.Rotations[7] = A(Turn(6));
            f.Rotations[4] = f.Rotations[8] = A(Turn(-18));
        }
        var saved = MotionDocument.Parse(Encoding.UTF8.GetBytes(raw.ToJson()));
        var result = CaptureCleanup.Process(saved, 1);
        for (var i = 0; i < result.Frames.Count; i++)
        {
            var a = World(result, i, 3, heel);
            var b = Vector3.Lerp(a, World(result, i, 4, front), .75f);
            Check(a.Y > .01f && Math.Abs(b.Y) < .0001f, "Grounding used joint height instead of the skinned sole");
        }
    }

    static void FloorAndGlide()
    {
        foreach (var scale in new[] { .5f, 2f })
        {
            var raw = Stance(51);
            foreach (var bone in raw.Bones) bone.RestPosition = A(V(bone.RestPosition) * scale);
            for (var i = 0; i < raw.Frames.Count; i++)
            {
                var f = raw.Frames[i];
                f.Positions[0] = [0, .88f, i * .01f];
                f.Rotations[3] = f.Rotations[7] = A(Turn(-30)); // heel below the toes
                foreach (var p in f.Positions) (V(p) * scale).CopyTo(p);
            }
            var result = CaptureCleanup.Process(raw, 1);
            for (var i = 0; i < result.Frames.Count; i++)
            {
                Check(Math.Abs(World(result, i, 3).Y) < .0001f && World(result, i, 4).Y > .02f * scale, "A gliding heel sank or was flattened");
                if (i is >= 10 and <= 40)
                    Check(Math.Abs(World(result, i, 3).Z - i * .01f * scale) < .001f * scale, "Slow locomotion was locked in place");
            }
        }
    }

    static void DriftingFloor()
    {
        var raw = Stance(91);
        raw.StationaryJoints.Clear();
        for (int i = 0; i < raw.Frames.Count; i++)
        {
            raw.Frames[i].Positions[0][1] += .0013f * i;
            raw.Frames[i].Positions[0][2] = .014f * i;
        }
        var result = CaptureCleanup.Process(raw, .8f);
        for (int i = 0; i < result.Frames.Count; i++)
            Check(Math.Abs(World(result, i, 4).Y) < .0002f, "A slowly drifting floor left a travelling foot in the air");
        Check(World(result, 85, 4).Z > 1, "Floor drift correction stopped forward travel");
    }
    static void LiftedFoot()
    {
        var raw = Stance(41);
        for (var i = 0; i < raw.Frames.Count; i++)
            raw.Frames[i].Rotations[5] = A(Turn(-55 * Math.Clamp((i - 8) / 12f, 0, 1)));
        var result = CaptureCleanup.Process(raw, 1);
        for (var i = 0; i < result.Frames.Count; i++)
            Check(Math.Abs(World(result, i, 4).Y) < .0002f, "Support foot lifted during a swing");
        Check(World(result, 32, 8).Y > .45f && World(result, 32, 8).Z > .7f, "False stationary evidence pulled a raised foot down");
    }

    static void Jump()
    {
        foreach (var height in new[] { .1f, .32f })
        {
            var raw = Stance(61);
            for (var i = 16; i < 45; i++)
            {
                var arc = MathF.Sin(MathF.PI * (i - 15) / 30);
                raw.Frames[i].Positions[0][1] += height * arc * arc;
            }
            // Both predictions stay high, even at the nearly stationary apex.
            var result = CaptureCleanup.Process(raw, 1);
            Check(World(result, 30, 4).Y > .85f * height, "Jump apex was mistaken for floor drift");
            Check(Math.Abs(World(result, 7, 4).Y) < .0001f && Math.Abs(World(result, 53, 4).Y) < .0001f, "Takeoff or landing hovered");
            for (var i = 1; i < result.Frames.Count; i++)
            {
                var y = World(result, i, 4).Y;
                Check(y >= -.0001f && Math.Abs(y - World(result, i - 1, 4).Y) < .13f * height, "Grounding introduced a vertical jump or penetration");
            }
        }
    }

    static void PlantTransitions()
    {
        var raw = Stance(61);
        for (var i = 0; i < raw.Frames.Count; i++)
            raw.Frames[i].Positions[0][0] = .002f * i + .025f * Math.Clamp(i - 20, 0, 20);
        var result = CaptureCleanup.Process(raw, 1);
        raw.Space = MotionSpace.CameraRelative;
        var filtered = CaptureCleanup.Process(raw, 1);
        var previous = World(result, 0, 4).X - World(filtered, 0, 4).X;
        for (var i = 1; i < raw.Frames.Count; i++)
        {
            var dx = World(result, i, 4).X - World(filtered, i, 4).X;
            Check(Math.Abs(dx - previous) < .009f, "Plant correction snapped at onset or release");
            previous = dx;
        }
        Check(Vector3.Distance(World(result, 1, 4), World(result, 12, 4)) < .0003f
            && Vector3.Distance(World(result, 48, 4), World(result, 59, 4)) < .0003f, "Endpoint plants still slide");
        Check(World(result, 59, 4).X - World(result, 1, 4).X > .5f, "Releasing a plant erased the stride");
    }

    static void GroundBypass()
    {
        var raw = Stance(31);
        foreach (var f in raw.Frames) f.Positions[0][1] = .91f;
        Check(CaptureCleanup.Process(raw, 0).ToJson() == raw.ToJson(), "Zero strength grounded a raw capture");
        raw.Space = MotionSpace.CameraRelative;
        var camera = CaptureCleanup.Process(raw, 1);
        Check(Math.Abs(World(camera, 15, 4).Y + .04f) < .0001f, "Camera coordinates were treated as a world floor");
        raw.Space = MotionSpace.WorldRelative;
        for (var i = 10; i <= 20; i++) raw.Frames[i].Evidence[3] = JointEvidence.Unobserved;
        var visible = CaptureCleanup.Process(raw, 1);
        Check(Math.Abs(World(visible, 5, 4).Y) < .0001f && Math.Abs(World(visible, 15, 4).Y + .04f) < .0001f,
            "Grounding inferred a stance through a prolonged dropout");
    }

    static MotionDocument Arms()
    {
        var doc = new MotionDocument { SourceFps = 30, Space = MotionSpace.WorldRelative };
        void Bone(BoneRole role, int parent, Vector3 offset) => doc.Bones.Add(new()
        {
            Name = role.ToString(), Role = role, Parent = parent, RestPosition = A(offset)
        });
        // A T-pose at rest. Both arms hang slightly inward in the capture.
        Bone(BoneRole.Hips, -1, Vector3.UnitY);
        Bone(BoneRole.Spine0, 0, .2f * Vector3.UnitY);
        Bone(BoneRole.UpperArmL, 1, new(.19f, .28f, 0));
        Bone(BoneRole.LowerArmL, 2, new(.28f, 0, 0));
        Bone(BoneRole.HandL, 3, new(.26f, 0, 0));
        Bone(BoneRole.UpperArmR, 1, new(-.19f, .28f, 0));
        Bone(BoneRole.LowerArmR, 5, new(-.28f, 0, 0));
        Bone(BoneRole.HandR, 6, new(-.26f, 0, 0));
        Bone(BoneRole.UpperLegL, 0, .09f * Vector3.UnitX);
        Bone(BoneRole.UpperLegR, 0, -.09f * Vector3.UnitX);
        for (var i = 0; i < 31; i++)
        {
            var f = new MotionFrame { Time = i / 30d };
            doc.Frames.Add(f);
            f.Positions = doc.Bones.Select(b => A(V(b.RestPosition))).ToArray();
            f.Rotations = doc.Bones.Select(_ => A(Quaternion.Identity)).ToArray();
            f.Evidence = Enumerable.Repeat(JointEvidence.Reconstructed, doc.Bones.Count).ToArray();
            f.Rotations[0] = A(Quaternion.CreateFromAxisAngle(Vector3.UnitY, 1.7f));
            f.Rotations[2] = A(Quaternion.CreateFromAxisAngle(Vector3.UnitZ, -1.68f));
            f.Rotations[5] = A(Quaternion.CreateFromAxisAngle(Vector3.UnitZ, 1.68f));
            f.Rotations[4] = f.Rotations[7] = A(Turn(25));
        }
        return doc;
    }

    static void HangingHands()
    {
        var raw = Arms();
        Check(CaptureCleanup.Process(raw, 0).ToJson() == raw.ToJson(), "Raw hands moved");
        var clean = CaptureCleanup.Process(raw, 1);
        ReadOnlySpan<Vector3> axes = [Vector3.UnitX, Vector3.UnitY];
        foreach (var hand in new[] { 4, 7 })
        {
            for (var i = 0; i < raw.Frames.Count; i++)
            {
                var shoulder = World(clean, i, hand - 2);
                var elbow = World(clean, i, hand - 1);
                var wrist = World(clean, i, hand);
                var outwards = Vector3.Normalize(shoulder - World(clean, i, 1, new(0, .28f, 0)));
                var palm = new Vector3(hand == 4 ? .08f : -.08f, 0, 0);
                var offset = World(clean, i, hand, palm) - wrist;
                Check(Vector3.Dot(wrist + offset - World(clean, i, 0), outwards) is > .18f and < .22f,
                    "A hanging palm remained inside the hip or floated too far outside it");
                Check(Math.Abs(Vector3.Distance(shoulder, elbow) - .28f) < .0001f &&
                    Math.Abs(Vector3.Distance(elbow, wrist) - .26f) < .0001f, "Side clearance stretched the arm");
                foreach (var axis in axes)
                    Check(Vector3.Distance(World(clean, i, hand, axis) - wrist,
                        World(raw, i, hand, axis) - World(raw, i, hand)) < .0001f, "Hand orientation changed");
                Check(clean.Frames[i].Time == raw.Frames[i].Time, "Hand clearance changed timing");
            }
        }
    }

    static void HandInteractions()
    {
        var raw = Arms();
        raw.Space = MotionSpace.CameraRelative;
        raw.Contacts.Add(new() { Bone = "HandL", Start = raw.Frames[12].Time, End = raw.Frames[18].Time,
            Review = ContactReview.Confirmed });
        // Right hand crosses the body at waist height.
        foreach (var f in raw.Frames)
            f.Rotations[6] = A(Quaternion.CreateFromAxisAngle(Vector3.UnitZ, 1.1f));
        var clean = CaptureCleanup.Process(raw, 1);
        for (var i = 0; i < raw.Frames.Count; i++)
        {
            Check(Vector3.Distance(World(clean, i, 7), World(raw, i, 7)) < .0001f, "Crossed arm was pulled apart");
            var shift = Vector3.Distance(World(clean, i, 4), World(raw, i, 4));
            if (i is >= 12 and <= 18) Check(shift < .0001f, "Moved a hand in contact");
            if (i is 0 or 30) Check(shift > .04f, "Hand clearance did not recover on both sides of contact");
            if (i > 0) Check(Step(clean, i, 2) < 2, "Arm snapped at a contact boundary");
        }

        // The wrists can still be on their own sides when the fingers meet.
        raw = Arms();
        foreach (var f in raw.Frames)
        {
            f.Rotations[4] = A(Quaternion.CreateFromAxisAngle(Vector3.UnitZ, 1.68f - MathF.PI));
            f.Rotations[7] = A(Quaternion.CreateFromAxisAngle(Vector3.UnitZ, MathF.PI - 1.68f));
        }
        clean = CaptureCleanup.Process(raw, 1);
        foreach (var hand in new[] { 4, 7 })
            Check(Vector3.Distance(World(clean, 15, hand), World(raw, 15, hand)) < .0001f, "Inward palms were pulled apart");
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
