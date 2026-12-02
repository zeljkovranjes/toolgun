using System.Reflection;

namespace Toolgun.Hook.Compile;

/// <summary>
/// The engine's shader compiler as the patches use it: Sandbox.Engine.Shaders.ShaderCompile,
/// its options and its results, found by name and checked for the shape the patches rely on.
/// </summary>
internal sealed class ShaderTypes
{
	/// <summary>
	/// What <see cref="Find"/> found last, or null.
	/// </summary>
	internal static ShaderTypes Current { get; private set; }

	internal MethodInfo Compile;
	internal Type Options, Results, Program;
	internal PropertyInfo Success, Skipped, CompiledShader, Programs;
	internal PropertyInfo ProgramName, ProgramCombos, ProgramSource, ProgramSuccess, ProgramOutput;
	internal PropertyInfo ForceRecompile, SpirvDumpPath;

	/// <summary>
	/// ShaderCompile.Compile(string, string, ShaderCompileOptions, CancellationToken) returning
	/// Task&lt;Results&gt;, or null when any of it is gone or has another shape.
	/// </summary>
	internal static ShaderTypes Find( Assembly engine )
	{
		if ( Current is not null )
			return Current;

		var compiler = engine.GetType( "Sandbox.Engine.Shaders.ShaderCompile" );
		var options = engine.GetType( "Sandbox.Engine.Shaders.ShaderCompileOptions" );
		var results = compiler?.GetNestedType( "Results", BindingFlags.Public | BindingFlags.NonPublic );
		var program = results?.GetNestedType( "Program", BindingFlags.Public | BindingFlags.NonPublic );
		if ( options is null || !options.IsValueType || results is null || program is null )
			return null;

		var found = new ShaderTypes
		{
			Compile = compiler.GetMethod( "Compile", Patches.Statics, [typeof( string ), typeof( string ), options, typeof( CancellationToken )] ),
			Options = options,
			Results = results,
			Program = program,
			Success = results.GetProperty( "Success" ),
			Skipped = results.GetProperty( "Skipped" ),
			CompiledShader = results.GetProperty( "CompiledShader" ),
			Programs = results.GetProperty( "Programs" ),
			ProgramName = program.GetProperty( "Name" ),
			ProgramCombos = program.GetProperty( "ComboCount" ),
			ProgramSource = program.GetProperty( "Source" ),
			ProgramSuccess = program.GetProperty( "Success" ),
			ProgramOutput = program.GetProperty( "Output" ),
			ForceRecompile = options.GetProperty( "ForceRecompile" ),
			SpirvDumpPath = options.GetProperty( "SpirvDumpPath" ),
		};

		if ( found.Compile is null || found.Compile.ReturnType != typeof( Task<> ).MakeGenericType( results )
			|| found.Success?.PropertyType != typeof( bool ) || found.Skipped?.PropertyType != typeof( bool )
			|| found.CompiledShader?.PropertyType != typeof( byte[] )
			|| found.Programs?.PropertyType != typeof( List<> ).MakeGenericType( program )
			|| found.ProgramName?.PropertyType != typeof( string ) || found.ProgramCombos?.PropertyType != typeof( int )
			|| found.ProgramSource?.PropertyType != typeof( string ) || found.ProgramSuccess?.PropertyType != typeof( bool )
			|| found.ProgramOutput?.PropertyType != typeof( List<string> )
			|| found.ForceRecompile?.PropertyType != typeof( bool ) || found.SpirvDumpPath?.PropertyType != typeof( string ) )
			return null;

		return Current = found;
	}
}
