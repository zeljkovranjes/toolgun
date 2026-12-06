using System;
using System.Collections.Generic;
using System.Linq;
using System.Reflection;
using Editor;
using Editor.Mcp;
using Sandbox;
using Sandbox.Internal;
using Toolgun.Hook;

namespace Toolgun.Live;

/// <summary>
/// Adds the [McpTool] methods of the Tools*.cs assemblies to the editor's MCP server, beside
/// s&box's own: ToolRegistry.All, which tools/list, search_tools, describe_toolset and
/// call_tool all read, gets them after its own. A name s&box has already stays s&box's.
/// </summary>
public static class Entry
{
	static (string Name, MethodDescription Method)[] tools = [];

	// The library the tools' descriptions belong to, kept for their life.
	static TypeLibrary library;

	public static void Start( Assembly[] assemblies )
	{
		const BindingFlags Statics = BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic;
		var registry = typeof( McpResult ).Assembly.GetType( "Editor.Mcp.ToolRegistry" )?.GetMethod( "All", Statics, Type.EmptyTypes )
			?? throw new MissingMethodException( "Editor.Mcp.ToolRegistry.All()" );
		var create = typeof( TypeDescription ).GetMethod( "Create", Statics, [typeof( TypeLibrary ), typeof( Type ), typeof( bool ), typeof( TypeDescription )] )
			?? throw new MissingMethodException( "TypeDescription.Create(TypeLibrary, Type, bool, TypeDescription)" );

		// As the registry describes its built-in tools: a private library, dynamic descriptions.
		library = (TypeLibrary)Activator.CreateInstance( typeof( TypeLibrary ), nonPublic: true );
		var found = new List<(string Name, MethodDescription Method)>();
		foreach ( var type in assemblies.SelectMany( x => x.GetExportedTypes() ) )
		{
			if ( type.GetCustomAttribute<McpToolsetAttribute>() is null )
				continue;
			var description = (TypeDescription)create.Invoke( null, [library, type, true, null] );
			foreach ( var method in description.Methods )
			{
				if ( method.GetCustomAttribute<McpToolAttribute>()?.Name is { } name )
					found.Add( (name, method) );
			}
		}
		tools = found.ToArray();

		Api.Detour( registry, new Func<Func<IEnumerable<(string Name, MethodDescription Method)>>, IEnumerable<(string Name, MethodDescription Method)>>( All ) );
		Api.Log( $"MCP tools added ({tools.Length}): {string.Join( ", ", tools.Select( x => x.Name ) )}" );
	}

	/// <summary>Puts the toolgun button on the editor window, on the main thread.</summary>
	public static void Attach( object window ) => MainThread.Queue( () => ToolgunButton.Place( window as EditorMainWindow ) );

	static IEnumerable<(string Name, MethodDescription Method)> All( Func<IEnumerable<(string Name, MethodDescription Method)>> orig )
	{
		var own = orig();
		if ( tools.Length == 0 )
			return own;
		var all = own.ToList();
		var taken = new HashSet<string>( all.Select( x => x.Name ), StringComparer.Ordinal );
		foreach ( var tool in tools )
		{
			if ( taken.Add( tool.Name ) )
				all.Add( tool );
		}
		all.Sort( ( a, b ) => string.CompareOrdinal( a.Name, b.Name ) );
		return all;
	}
}
