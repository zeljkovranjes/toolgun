using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Numerics;
using System.Text.Json;
using System.Text.Json.Serialization;
using HumanoidMocap.Core.Mapping;

namespace HumanoidMocap.Core.Motion;
using Vector3 = System.Numerics.Vector3;

public enum MotionSpace { CameraRelative, WorldRelative }
public enum JointEvidence { Reconstructed, InferredGap, GeneratedIk, Unobserved, Authored }
public enum ContactReview { Suggested, Confirmed, Disabled }
public enum ObjectMotionSource { Unspecified = -1, Tracked, ImportedAnimation, CalibratedMarker, Manual }

/// <summary>Immutable source data by convention. Corrections produce a new document.</summary>
public sealed class MotionDocument
{
    public int Schema { get; set; } = 1;
    public string Name { get; set; } = "capture";
    public string Backend { get; set; } = "";
    public string ModelVersion { get; set; } = "";
    public string SourceSha256 { get; set; } = "";
    public string SourceVideo { get; set; } = "";
    public MotionOrigin? OriginalReconstruction { get; set; }
    public double SourceFps { get; set; }
    public MotionSpace Space { get; set; }
    public string Axes { get; set; } = "right-handed-x-right-y-up";
    public string Units { get; set; } = "metres";
    public bool MetricScaleCalibrated { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public CaptureSoles? Soles { get; set; }
    public List<MotionBone> Bones { get; set; } = new();
    public List<MotionFrame> Frames { get; set; } = new();
    public List<CameraObservation> Cameras { get; set; } = new();
    public List<PropTrack> Objects { get; set; } = new();
    public List<ContactInterval> Contacts { get; set; } = new();
    /// <summary>Backend stationary-joint probabilities, not visibility or 3D accuracy.
    /// Values follow Frames and remain separate from reviewed object contacts.</summary>
    public List<StationaryJointTrack> StationaryJoints { get; set; } = new();
    public List<MotionCorrection> Corrections { get; set; } = new();
    public List<string> Diagnostics { get; set; } = new();

    public static JsonSerializerOptions JsonOptions => new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase, PropertyNameCaseInsensitive = true,
        IncludeFields = true, // Vector3 support points
        WriteIndented = true, Converters = { new JsonStringEnumConverter() }
    };
    public string ToJson() => JsonSerializer.Serialize(this, JsonOptions);
    /// <summary>To a file at once: as one text a long capture could pass what a string holds. Only short ones are
    /// laid out to be read, which triples their size.</summary>
    public void Write(string path)
    {
        var options = JsonOptions;
        options.WriteIndented = Frames.Count <= 9000;
        using var file = File.Create(path);
        JsonSerializer.Serialize(file, this, options);
    }
    public static MotionDocument Parse(byte[] bytes)
    {
        var document = JsonSerializer.Deserialize<MotionDocument>(bytes, JsonOptions)
            ?? throw new FormatException("Empty motion document.");
        document.Validate();
        return document;
    }
    // Copy the large tracks directly. Serializing a complete capture to JSON here would
    // keep several copies of the frame data (UTF-16, UTF-8 and the result) in memory.
    public MotionDocument Copy()
    {
        Validate();
        var copy = (MotionDocument)MemberwiseClone();
        copy.OriginalReconstruction = OriginalReconstruction?.Copy();
        if (Soles != null) copy.Soles = new(Soles.Left.Copy(), Soles.Right.Copy());
        copy.Bones = Bones.ConvertAll(b => b.Copy());
        copy.Frames = Frames.ConvertAll(f => f.Copy());
        copy.Cameras = Cameras.ConvertAll(c => c.Copy());
        copy.Objects = Objects.ConvertAll(o => o.Copy());
        copy.Contacts = Contacts.ConvertAll(c => c.Copy());
        copy.StationaryJoints = StationaryJoints.ConvertAll(t => t.Copy());
        copy.Corrections = Corrections.ConvertAll(c => c.Copy());
        copy.Diagnostics = new(Diagnostics);
        return copy;
    }

    public void Validate()
    {
        if (Schema != 1 || !Enum.IsDefined(Space) || Units != "metres" || Axes != "right-handed-x-right-y-up")
            throw new FormatException("Unsupported motion schema, units or coordinate convention.");
        if(OriginalReconstruction is {} origin&&(string.IsNullOrWhiteSpace(origin.Path)||origin.Sha256 is not {Length:64}||origin.Sha256.Any(c=>!Uri.IsHexDigit(c))))
            throw new FormatException("Invalid original reconstruction reference.");
        if (Soles != null)
        {
            if (Soles.Left == null || Soles.Right == null) throw new FormatException("Missing foot support profile.");
            Soles.Left.Validate();
            Soles.Right.Validate();
        }
        if (!double.IsFinite(SourceFps) || SourceFps <= 0 || SourceFps > 1000)
            throw new FormatException("Invalid source frame rate.");
        if (Bones is null || Frames is null || Cameras is null || Contacts is null || Corrections is null || Diagnostics is null)
            throw new FormatException("Motion channel lists cannot be null.");
        if (Bones.Count is < 1 or > 1024 || Frames.Count is < 1 or > 108000)
            throw new FormatException("Motion exceeds the supported bone/frame budget or is empty.");
        foreach(var camera in Cameras)
            if(camera is null||camera.Frames is null||camera.ImageWidth.HasValue!=camera.ImageHeight.HasValue||
                camera.ImageWidth is <=0 or >65536||camera.ImageHeight is <=0 or >65536)
                throw new FormatException("Camera image dimensions must be a positive width/height pair, or both unknown.");
        var names = new HashSet<string>();
        for (var i = 0; i < Bones.Count; i++)
        {
            var b = Bones[i];
            if (b is null || string.IsNullOrWhiteSpace(b.Name) || !names.Add(b.Name) || b.Parent < -1 || b.Parent >= i)
                throw new FormatException("Bones must have unique names and parents before children.");
            CheckVector(b.RestPosition, 3); CheckRotation(b.RestRotation);
        }
        double previous = double.NegativeInfinity;
        foreach (var f in Frames)
        {
            if (f is null || !double.IsFinite(f.Time) || f.Time <= previous)
                throw new FormatException("Timestamps must be finite and strictly increasing.");
            previous = f.Time;
            if (f.Positions?.Length != Bones.Count || f.Rotations?.Length != Bones.Count || f.Evidence?.Length != Bones.Count
                || (f.Confidence is not null && f.Confidence.Length != Bones.Count))
                throw new FormatException("Frame channels do not match skeleton.");
            for (var j = 0; j < Bones.Count; j++)
            {
                CheckVector(f.Positions[j], 3); CheckRotation(f.Rotations[j]);
                if(!Enum.IsDefined(f.Evidence[j]))throw new FormatException("Unknown joint evidence label.");
                if (f.Confidence?[j] is float c && (!float.IsFinite(c) || c < 0 || c > 1))
                    throw new FormatException("Invalid backend confidence.");
            }
        }
        foreach (var c in Contacts)
        {
            if (c is null || c.Start < Frames[0].Time || c.End > Frames[^1].Time || c.End < c.Start || !double.IsFinite(c.Start+c.End))
                throw new FormatException("Contact interval is outside the clip.");
            CheckVector(c.LocalTarget,3);
            if(c.LocalRotation is not null)CheckRotation(c.LocalRotation);
            if (!Enum.IsDefined(typeof(ContactReview),c.Review)) throw new FormatException("Unknown contact review state.");
            if(c.TargetKeys is null)throw new FormatException("Contact target keys cannot be null.");
            if(c.FingerTargets is null||c.FingerTargets.Count>10)throw new FormatException("At most ten finger targets are supported per contact.");
            var fingerBindings=new HashSet<string>();
            foreach(var finger in c.FingerTargets)
            {
                if(finger is null||!IsDistal(finger.Role)||string.IsNullOrWhiteSpace(finger.TargetKey)
                    ||!fingerBindings.Add(finger.TargetKey+"/"+finger.Role)||!float.IsFinite(finger.MaximumDegrees)||finger.MaximumDegrees<=0||finger.MaximumDegrees>45)
                    throw new FormatException("Finger targets need a unique distal role, target-rig key and correction limit in (0,45] degrees.");
                CheckVector(finger.LocalPoint,3);CheckVector(finger.LocalTarget,3);
                if(finger.SlideOrigin is not null)CheckVector(finger.SlideOrigin,3);
                var hand=Bones.FirstOrDefault(b=>b.Name==c.Bone)?.Role;
                if(hand is not (BoneRole.HandL or BoneRole.HandR)||finger.Role.ToString().EndsWith("L",StringComparison.Ordinal)!=(hand==BoneRole.HandL))
                    throw new FormatException("Finger target must belong to the contact's hand.");
            }
            double previousKey=double.NegativeInfinity;
            foreach(var key in c.TargetKeys)
            {
                if(key is null||!double.IsFinite(key.Time)||key.Time<=previousKey||key.Time<c.Start||key.Time>c.End)
                    throw new FormatException("Sliding contact keys must increase within the contact interval.");
                CheckVector(key.Position,3);previousKey=key.Time;
            }
        }
        PropContactMotion.ValidateObjects(this);
        if(StationaryJoints is null||StationaryJoints.Count>Bones.Count)throw new FormatException("Invalid stationary-joint tracks.");
        var stationaryNames=new HashSet<string>();
        foreach(var track in StationaryJoints)
            if(track is null||!stationaryNames.Add(track.Bone)||!names.Contains(track.Bone)||string.IsNullOrWhiteSpace(track.Source)
                ||track.Probability is null||track.Probability.Length!=Frames.Count||track.Probability.Any(p=>!float.IsFinite(p)||p<0||p>1))
                throw new FormatException("Stationary-joint probabilities must identify their source and match the motion frames.");
    }
    static void CheckVector(float[] v, int n)
    {
        if (v is null || v.Length != n || Array.Exists(v, x => !float.IsFinite(x)))
            throw new FormatException("Invalid transform channel.");
    }
    static void CheckRotation(float[] q)
    {
        CheckVector(q, 4);
        if (Math.Abs(Q(q).LengthSquared()-1) > .01f) throw new FormatException("Rotation must be a unit quaternion (xyzw).");
    }
    public static Vector3 V(float[] p) => new(p[0],p[1],p[2]);
    public static Quaternion Q(float[] q) => new(q[0],q[1],q[2],q[3]);
    public static float[] A(Vector3 p) => new[] { p.X,p.Y,p.Z };
    public static float[] A(Quaternion q) => new[] { q.X,q.Y,q.Z,q.W };

    static bool IsDistal(BoneRole role)=>role is BoneRole.ThumbDistL or BoneRole.IndexDistL or BoneRole.MiddleDistL
        or BoneRole.RingDistL or BoneRole.PinkyDistL or BoneRole.ThumbDistR or BoneRole.IndexDistR or BoneRole.MiddleDistR or BoneRole.RingDistR or BoneRole.PinkyDistR;
}

public sealed class MotionOrigin
{
    public string Path { get; set; } = "";
    public string Sha256 { get; set; } = "";

    internal MotionOrigin Copy() => (MotionOrigin)MemberwiseClone();
}

public sealed class MotionBone
{
    public string Name { get; set; } = "";
    public int Parent { get; set; } = -1;
    public BoneRole? Role { get; set; }
    public string Group { get; set; } = "body";
    public float[] RestPosition { get; set; } = new float[3];
    public float[] RestRotation { get; set; } = new float[]{0,0,0,1};

    internal MotionBone Copy()
    {
        var copy = (MotionBone)MemberwiseClone();
        copy.RestPosition = (float[])RestPosition.Clone();
        copy.RestRotation = (float[])RestRotation.Clone();
        return copy;
    }
}
public sealed class MotionFrame
{
    public double Time { get; set; }
    public float[][] Positions { get; set; } = Array.Empty<float[]>();
    public float[][] Rotations { get; set; } = Array.Empty<float[]>();
    public JointEvidence[] Evidence { get; set; } = Array.Empty<JointEvidence>();
    public float?[]? Confidence { get; set; }

    internal MotionFrame Copy()
    {
        var copy = (MotionFrame)MemberwiseClone();
        copy.Positions = Array.ConvertAll(Positions, p => (float[])p.Clone());
        copy.Rotations = Array.ConvertAll(Rotations, q => (float[])q.Clone());
        copy.Evidence = (JointEvidence[])Evidence.Clone();
        copy.Confidence = (float?[]?)Confidence?.Clone();
        return copy;
    }
}
public sealed class CameraObservation
{
    public string Id { get; set; } = "";
    public string Source { get; set; } = "";
    public bool Calibrated { get; set; }
    public bool Synchronized { get; set; }
    public double TimeOffset { get; set; }
    /// <summary>Pixel dimensions associated with Intrinsics, after the decoder's orientation.
    /// Null for older captures or unknown image geometry; principal point alone does not determine them.</summary>
    public int? ImageWidth { get; set; }
    public int? ImageHeight { get; set; }
    public float[]? Intrinsics { get; set; }
    public float[]? Distortion { get; set; }
    /// <summary>Estimated direction of "up" (against gravity) in this document's space, as seen from this
    /// camera; null when unknown.</summary>
    public float[]? Up { get; set; }
    public List<MotionFrame> Frames { get; set; } = new();

    internal CameraObservation Copy()
    {
        var copy = (CameraObservation)MemberwiseClone();
        copy.Intrinsics = (float[]?)Intrinsics?.Clone();
        copy.Distortion = (float[]?)Distortion?.Clone();
        copy.Up = (float[]?)Up?.Clone();
        copy.Frames = Frames.ConvertAll(f => f.Copy());
        return copy;
    }
}
public sealed class PropTrack
{
    public string Id { get; set; } = "";
    public string ModelPath { get; set; } = "";
    /// <summary>Optional earlier object whose root parents this object's root. A detached
    /// object uses its own independent root track with no ParentObject.</summary>
    public string? ParentObject { get; set; }
    public ObjectMotionSource Source { get; set; } = ObjectMotionSource.Unspecified;
    public MotionSpace Space { get; set; }
    public List<MotionBone> Bones { get; set; } = new();
    public List<MotionFrame> Frames { get; set; } = new();
    /// <summary>Actual rigid contact geometry in object-bone-local metre coordinates.
    /// Not exported as character skin or reconstructed from hand motion.</summary>
    public List<PropSurface> Surfaces { get; set; } = new();

    internal PropTrack Copy()
    {
        var copy = (PropTrack)MemberwiseClone();
        copy.Bones = Bones.ConvertAll(b => b.Copy());
        copy.Frames = Frames.ConvertAll(f => f.Copy());
        copy.Surfaces = Surfaces.ConvertAll(s => s.Copy());
        return copy;
    }
}
public sealed class PropSurface
{
    public string Bone { get; set; } = "";
    public string Source { get; set; } = "";
    public float[][] Vertices { get; set; } = Array.Empty<float[]>();
    public int[] Triangles { get; set; } = Array.Empty<int>();

    internal PropSurface Copy()
    {
        var copy = (PropSurface)MemberwiseClone();
        copy.Vertices = Array.ConvertAll(Vertices, v => (float[])v.Clone());
        copy.Triangles = (int[])Triangles.Clone();
        return copy;
    }
}
public sealed class ContactInterval
{
    public string Bone { get; set; } = "";
    public string Object { get; set; } = "";
    public string ObjectBone { get; set; } = "";
    public double Start { get; set; }
    public double End { get; set; }
    public float[] LocalTarget { get; set; } = new float[3];
    /// <summary>Optional reviewed wrist orientation in the object bone's coordinates,
    /// XYZW. Null preserves captured orientation, including on older contacts.</summary>
    public float[]? LocalRotation { get; set; }
    public bool Sliding { get; set; }
    /// <summary>Object-bone-local metre positions at source-video timestamps. Required
    /// for a sliding constraint; not inferred from the hand model.</summary>
    public List<ContactTargetKey> TargetKeys { get; set; } = new();
    public List<FingerContactTarget> FingerTargets { get; set; } = new();
    public ContactReview Review { get; set; }
    public string Reason { get; set; } = "";

    internal ContactInterval Copy()
    {
        var copy = (ContactInterval)MemberwiseClone();
        copy.LocalTarget = (float[])LocalTarget.Clone();
        copy.LocalRotation = (float[]?)LocalRotation?.Clone();
        copy.TargetKeys = TargetKeys.ConvertAll(k => k.Copy());
        copy.FingerTargets = FingerTargets.ConvertAll(t => t.Copy());
        return copy;
    }
}
public sealed class ContactTargetKey
{
    public double Time { get; set; }
    public float[] Position { get; set; } = new float[3];

    internal ContactTargetKey Copy()
    {
        var copy = (ContactTargetKey)MemberwiseClone();
        copy.Position = (float[])Position.Clone();
        return copy;
    }
}

/// <summary>Explicit target-rig finger point, not a reconstructed skin surface.
/// Metre offsets are relative to the distal bone and the contact's object bone.</summary>
public sealed class FingerContactTarget
{
    public BoneRole Role { get; set; }
    public string TargetKey { get; set; } = "";
    public float[] LocalPoint { get; set; } = new float[3];
    public float[] LocalTarget { get; set; } = new float[3];
    public float MaximumDegrees { get; set; } = 25;
    /// <summary>Parent wrist target at placement time. Sliding keys translate the
    /// finger target by the same change in object-local wrist position.</summary>
    public float[]? SlideOrigin { get; set; }

    internal FingerContactTarget Copy()
    {
        var copy = (FingerContactTarget)MemberwiseClone();
        copy.LocalPoint = (float[])LocalPoint.Clone();
        copy.LocalTarget = (float[])LocalTarget.Clone();
        copy.SlideOrigin = (float[]?)SlideOrigin?.Clone();
        return copy;
    }
}
public sealed class StationaryJointTrack
{
    public string Bone { get; set; } = "";
    public string Source { get; set; } = "";
    public float[] Probability { get; set; } = Array.Empty<float>();

    internal StationaryJointTrack Copy()
    {
        var copy = (StationaryJointTrack)MemberwiseClone();
        copy.Probability = (float[])Probability.Clone();
        return copy;
    }
}
public sealed class MotionCorrection
{
    public string Type { get; set; } = "";
    public double Start { get; set; }
    public double End { get; set; }
    public Dictionary<string,float> Settings { get; set; } = new();

    internal MotionCorrection Copy()
    {
        var copy = (MotionCorrection)MemberwiseClone();
        copy.Settings = new(Settings);
        return copy;
    }
}
