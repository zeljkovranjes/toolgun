using System.Collections.Generic;

namespace HumanoidMocap.Core.Formats.Fbx;

public sealed class FbxNode
{
    public string Name { get; }
    public List<object> Properties { get; } = new();
    public List<FbxNode> Children { get; } = new();

    public FbxNode(string name) => Name = name;
}
