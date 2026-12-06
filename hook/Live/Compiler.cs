using System.Diagnostics;
using System.Reflection;
using System.Reflection.Metadata;
using System.Reflection.PortableExecutable;
using System.Runtime.Loader;
using System.Text;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Text;

namespace Toolgun.Hook.Live;

/// <summary>
/// Compiles Live/Source with the Roslyn s&amp;box ships, against the assemblies beside
/// Sandbox.Tools and the runtime's, and loads the result. Entry, Button and Shared make the
/// core every other file builds on; each Tools*.cs is an assembly of its own, so a file that
/// no longer compiles against this s&amp;box drops only its tools.
/// </summary>
internal static class Compiler
{
	const string Prefix = "live/";

	internal static Compiled Build( Assembly tools )
	{
		var clock = Stopwatch.StartNew();
		var sources = Sources();
		var references = References( tools );
		var core = sources.Where( x => !Path.GetFileName( x.Key ).StartsWith( "Tools", StringComparison.Ordinal ) ).ToArray();
		var (coreImage, errors) = Emit( "toolgun-live", core, references );
		if ( coreImage is null )
		{
			Log.Write( $"toolgun button and MCP tools not added: Live/Source does not compile against this s&box:{errors}" );
			return null;
		}
		var coreAssembly = AssemblyLoadContext.Default.LoadFromStream( new MemoryStream( coreImage ) );

		var withCore = references.Append( MetadataReference.CreateFromImage( coreImage ) ).ToArray();
		var toolAssemblies = new List<Assembly>();
		foreach ( var file in sources.Where( x => !core.Contains( x ) ) )
		{
			var name = Path.GetFileNameWithoutExtension( file.Key );
			var (image, fileErrors) = Emit( $"toolgun-live-{name}", [file], withCore );
			if ( image is null )
			{
				Log.Write( $"MCP tools of {name}.cs left out: it does not compile against this s&box:{fileErrors}" );
				continue;
			}
			toolAssemblies.Add( AssemblyLoadContext.Default.LoadFromStream( new MemoryStream( image ) ) );
		}
		Log.Write( $"toolgun live code compiled in {clock.ElapsedMilliseconds} ms ({references.Length} references)" );
		return new Compiled( coreAssembly, toolAssemblies.ToArray() );
	}

	static KeyValuePair<string, string>[] Sources()
	{
		var assembly = typeof( Compiler ).Assembly;
		return assembly.GetManifestResourceNames()
			.Where( x => x.StartsWith( Prefix, StringComparison.Ordinal ) )
			.Order( StringComparer.Ordinal )
			.Select( x =>
			{
				using var reader = new StreamReader( assembly.GetManifestResourceStream( x ) );
				return KeyValuePair.Create( x[Prefix.Length..], reader.ReadToEnd() );
			} )
			.ToArray();
	}

	static (byte[] Image, string Errors) Emit( string name, IEnumerable<KeyValuePair<string, string>> files, IEnumerable<MetadataReference> references )
	{
		var parse = new CSharpParseOptions( LanguageVersion.Latest );
		var trees = files.Select( x => CSharpSyntaxTree.ParseText( SourceText.From( x.Value, Encoding.UTF8 ), parse, $"Live/Source/{x.Key}" ) );
		var options = new CSharpCompilationOptions( OutputKind.DynamicallyLinkedLibrary,
			optimizationLevel: OptimizationLevel.Release, concurrentBuild: false, nullableContextOptions: NullableContextOptions.Disable );
		var compilation = CSharpCompilation.Create( name, trees, references, options );
		using var image = new MemoryStream();
		var result = compilation.Emit( image );
		if ( result.Success )
			return (image.ToArray(), null);
		var errors = result.Diagnostics.Where( x => x.Severity == DiagnosticSeverity.Error ).Take( 12 ).Select( x => $"{Environment.NewLine}  {x}" );
		return (null, string.Concat( errors ));
	}

	// Every managed assembly beside Sandbox.Tools (bin/managed) and the runtime's, and the hook,
	// whose Api the sources call. Read as metadata only: nothing is loaded.
	static MetadataReference[] References( Assembly tools )
	{
		// Sandbox.Tools from bytes has no location: its folder is bin/managed beside sbox-dev.
		var managed = string.IsNullOrEmpty( tools.Location ) ? Path.Combine( Api.Engine, "bin", "managed" ) : Path.GetDirectoryName( tools.Location );
		var folders = new[] { managed, Path.GetDirectoryName( typeof( object ).Assembly.Location ) };
		var seen = new HashSet<string>( StringComparer.OrdinalIgnoreCase );
		var references = new List<MetadataReference>();
		foreach ( var folder in folders.Where( x => !string.IsNullOrEmpty( x ) ).Distinct() )
		{
			foreach ( var file in Directory.EnumerateFiles( folder, "*.dll" ) )
			{
				if ( seen.Add( Path.GetFileName( file ) ) && IsAssembly( file ) )
					references.Add( MetadataReference.CreateFromFile( file ) );
			}
		}
		references.Add( MetadataReference.CreateFromFile( typeof( Compiler ).Assembly.Location ) );
		return references.ToArray();
	}

	static bool IsAssembly( string file )
	{
		try
		{
			using var pe = new PEReader( File.OpenRead( file ) );
			return pe.HasMetadata && pe.GetMetadataReader().IsAssembly;
		}
		catch ( BadImageFormatException )
		{
			return false;
		}
	}
}

/// <summary>
/// The compiled core (Toolgun.Live.Entry) and the tool assemblies it registers.
/// </summary>
internal sealed class Compiled( Assembly core, Assembly[] tools )
{
	readonly Type entry = core.GetType( "Toolgun.Live.Entry", true );

	// Adds the tools to s&box's MCP registry.
	internal void Start() => entry.GetMethod( "Start" ).Invoke( null, [tools] );

	// Puts the button on the editor window, on the main thread.
	internal void Attach( object window ) => entry.GetMethod( "Attach" ).Invoke( null, [window] );
}
