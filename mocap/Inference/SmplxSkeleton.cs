#nullable enable
using System;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Numerics;
using System.Security.Cryptography;
using System.Threading;
using HumanoidMocap.Core.Motion;

namespace HumanoidMocap.EditorTools.Inference;
using Vector3=System.Numerics.Vector3;

/// <summary>SMPL-X neutral, first 22 joints/10 shape coefficients, as used by GVHMR FK.
/// This does not reconstruct hands, faces, skin surfaces or confidence scores.</summary>
public sealed class SmplxSkeleton
{
    public const string NeutralSha256="376021446ddc86e99acacd795182bbef903e61d33b76b9d8b359c2b0865bd992";
    static readonly int[] parents={-1,0,0,0,1,2,3,4,5,6,7,8,9,9,9,12,13,14,16,17,18,19};
    public static ReadOnlySpan<int> Parents=>parents;
    readonly Vector3[] template=new Vector3[22];
    readonly Vector3[] shapeDirections=new Vector3[22*10];
    public sealed record Frame(Vector3[] Position,Quaternion[] Orientation,Vector3[] LocalPosition);
    internal CaptureSoles? Soles { get; }
    public SmplxSkeleton(string path,CancellationToken cancellation=default,ReadOnlySpan<float> bodyShape=default)
    {
        cancellation.ThrowIfCancellationRequested();
        if(!FileChecksum.Matches(path,NeutralSha256))
            throw new InvalidDataException("SMPL-X neutral model does not match the pinned version.");
        using var archive=ZipFile.OpenRead(path);
        var vertices=NumpyArray.Read(archive,"v_template.npy",cancellation);
        var regressor=NumpyArray.Read(archive,"J_regressor.npy",cancellation);
        var directions=NumpyArray.Read(archive,"shapedirs.npy",cancellation);
        var hierarchy=NumpyArray.Read(archive,"kintree_table.npy",cancellation);
        if(!vertices.Shape.SequenceEqual(new[]{10475,3})||!regressor.Shape.SequenceEqual(new[]{55,10475})||
           !directions.Shape.SequenceEqual(new[]{10475,3,400})||!hierarchy.Shape.SequenceEqual(new[]{2,55}))
            throw new InvalidDataException("Unexpected SMPL-X neutral array shapes.");
        for(var j=0;j<22;j++)
        {
            cancellation.ThrowIfCancellationRequested();
            if(j>0&&hierarchy.Values[j]!=parents[j])throw new InvalidDataException("Unexpected SMPL-X joint hierarchy.");
            for(var v=0;v<10475;v++)
            {
                var coefficient=regressor.Values[j*10475+v];if(coefficient==0)continue;
                template[j]+=new Vector3(vertices.Values[v*3],vertices.Values[v*3+1],vertices.Values[v*3+2])*coefficient;
                for(var beta=0;beta<10;beta++)shapeDirections[j*10+beta]+=new Vector3(
                    directions.Values[(v*3)*400+beta],directions.Values[(v*3+1)*400+beta],directions.Values[(v*3+2)*400+beta])*coefficient;
            }
        }
        if(!bodyShape.IsEmpty)
        {
            var skin=NumpyArray.Read(archive,"weights.npy",cancellation);
            if(!skin.Shape.SequenceEqual(new[]{10475,55}))throw new InvalidDataException("Unexpected SMPL-X skin dimensions.");
            var rest=RestPose(bodyShape);
            Soles=new(FitSole(7,10,vertices.Values,directions.Values,skin.Values,rest,bodyShape),
                      FitSole(8,11,vertices.Values,directions.Values,skin.Values,rest,bodyShape));
        }
    }

    // Keep only the extremal contact samples, not a mesh. The caller has the
    // verified model open already; replaying a saved motion needs no weights.
    static CaptureSole FitSole(int ankle,int toe,float[] vertices,float[] directions,float[] skin,Vector3[] rest,ReadOnlySpan<float> shape)
    {
        var points=new List<(Vector3 Position,float ToeWeight)>();
        for(var v=0;v<vertices.Length/3;v++)
        {
            var weight=skin[v*55+ankle]+skin[v*55+toe];
            if(weight<.5f)continue;
            var position=new Vector3(vertices[v*3],vertices[v*3+1],vertices[v*3+2]);
            for(var b=0;b<shape.Length;b++)
            {
                var index=v*1200+b;
                position+=new Vector3(directions[index],directions[index+400],directions[index+800])*shape[b];
            }
            points.Add((position,skin[v*55+toe]/weight));
        }
        // Sample downward directions through heel strike, roll, toe-off and
        // lateral tilt. Select on the shaped, not the average, foot.
        var selected=new HashSet<int>();
        for(int pitch=-90;pitch<=90;pitch+=15)
        for(int roll=-60;roll<=60;roll+=15)
        {
            var rotation=Quaternion.CreateFromYawPitchRoll(0,pitch*MathF.PI/180,roll*MathF.PI/180);
            var up=Vector3.Transform(Vector3.UnitY,rotation);
            int best=0;
            for(int i=1;i<points.Count;i++)
                if(Vector3.Dot(points[i].Position,up)<Vector3.Dot(points[best].Position,up))best=i;
            selected.Add(best);
        }
        var sole=new CaptureSole(new Vector3[selected.Count],new Vector3[selected.Count],new float[selected.Count]);
        int n=0;
        foreach(var index in selected)
        {
            var (p,w)=points[index];
            // Conservative contact skin for the small influence of other bones
            // omitted from this two-joint envelope (about 1.6 mm on an adult).
            var support=p-Vector3.UnitY*(.004f*Vector3.Distance(rest[ankle],rest[ankle-3]));
            sole.Heel[n]=(support-rest[ankle])*(1-w);
            sole.Forefoot[n]=(support-rest[toe])*w;
            sole.ToeWeight[n++]=w;
        }
        return sole;
    }
    /// <summary>The rest joints made left-right symmetric about the pelvis, with a straight spine: centre joints on its centre line,
    /// left and right joints mirrored with their heights and depths averaged. The shaped joints carry small
    /// asymmetries (a hip joint 1 cm higher than the other, the neck 1.6 cm to one side) that retargeting read
    /// as a lean, tipping every capture's torso about 5 degrees to the same side. Pose rotations are unchanged.</summary>
    public static Vector3[] Symmetric(Vector3[] rest)
    {
        if(rest.Length!=22)throw new ArgumentException("Expected 22 SMPL-X body joints.");
        var result=(Vector3[])rest.Clone();var centre=rest[0].X;
        foreach(var j in new[]{3,6,9,12,15})result[j]=rest[j] with{X=centre};
        // The three spine joints on the straight line from the pelvis to the neck, at their own heights. The body
        // model's rest spine is kinked (its middle segment tilts about 30 degrees forward), and retargeting copies
        // bone directions, so every character stood with a hunch in the middle of its back.
        var pelvis=result[0];var neck=result[12];
        foreach(var j in new[]{3,6,9})
        {
            var t=(result[j].Y-pelvis.Y)/(neck.Y-pelvis.Y);
            if(float.IsFinite(t))result[j]=Vector3.Lerp(pelvis,neck,Math.Clamp(t,0,1));
        }
        foreach(var (left,right) in new[]{(1,2),(4,5),(7,8),(10,11),(13,14),(16,17),(18,19),(20,21)})
        {
            var half=((rest[left].X-centre)-(rest[right].X-centre))*.5f;
            var y=(rest[left].Y+rest[right].Y)*.5f;var z=(rest[left].Z+rest[right].Z)*.5f;
            result[left]=new Vector3(centre+half,y,z);result[right]=new Vector3(centre-half,y,z);
        }
        return result;
    }
    public Vector3[] RestPose(ReadOnlySpan<float> betas)
    {
        if(betas.Length!=10)throw new ArgumentException("SMPL-X skeleton requires ten shape coefficients.");
        var joints=(Vector3[])template.Clone();
        for(var b=0;b<10;b++)
        {if(!float.IsFinite(betas[b]))throw new ArgumentException("Non-finite body shape.");for(var j=0;j<22;j++)joints[j]+=shapeDirections[j*10+b]*betas[b];}
        return joints;
    }
    public Frame Forward(ReadOnlySpan<float> betas,ReadOnlySpan<Quaternion> bodyPose,Quaternion rootOrientation,Vector3 translation)
    {
        if(bodyPose.Length!=21)throw new ArgumentException("Expected 21 body rotations.");
        var rest=RestPose(betas);var positions=new Vector3[22];var rotations=new Quaternion[22];var local=new Vector3[22];
        for(var j=0;j<22;j++)
        {
            var parent=parents[j];local[j]=j==0?rest[j]+translation:rest[j]-rest[parent];
            var rotation=j==0?rootOrientation:bodyPose[j-1];
            if(!float.IsFinite(rotation.LengthSquared())||rotation.LengthSquared()<1e-12f)throw new ArgumentException("Invalid body rotation.");
            rotation=Quaternion.Normalize(rotation);
            rotations[j]=j==0?rotation:Quaternion.Normalize(rotations[parent]*rotation);
            positions[j]=j==0?local[j]:positions[parent]+Vector3.Transform(local[j],rotations[parent]);
        }
        return new(positions,rotations,local);
    }
}
