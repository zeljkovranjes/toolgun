using System.Diagnostics;
using System.IO.Pipes;
using System.Net.Sockets;
using System.Text;

namespace Toolgun.Hook.Speed;

/// <summary>
/// A diagnostic, off unless asked for: records a CPU sample trace (.nettrace, what dotnet-trace's
/// cpu-sampling writes) of the editor's own start, from the first s&amp;box assembly to 3 s after
/// the editor window. It talks to the runtime's diagnostics server over its own IPC channel
/// (the named pipe dotnet-diagnostic-PID on Windows and under Proton, the socket in TMPDIR
/// elsewhere), so it also works where no outside tool can attach, such as a Steam launch under
/// Proton. Asked for with TOOLGUN_SPEED_TRACE=1 or, for launches whose environment cannot be
/// set, a file named trace-next beside the hook log (used once, then deleted). The trace is
/// written beside the hook log.
/// </summary>
internal static class Trace
{
	const ulong RuntimeKeywords = 0x14C14FCCBD; // dotnet-trace's cpu-sampling profile
	static Stream session;
	static ulong sessionId;
	static Task copy;

	internal static void StartIfAsked()
	{
		try
		{
			var folder = Speedup.Folder;
			var flag = Path.Combine( folder, "trace-next" );
			var asked = Environment.GetEnvironmentVariable( "TOOLGUN_SPEED_TRACE" ) == "1";
			if ( !asked && File.Exists( flag ) )
			{
				File.Delete( flag );
				asked = true;
			}
			if ( !asked )
				return;

			var file = Path.Combine( folder, $"trace-{DateTime.Now:yyyyMMdd-HHmmss}.nettrace" );
			session = Connect();
			session.Write( CollectTracing() );
			sessionId = BitConverter.ToUInt64( Response( session ) );
			var output = File.Create( file );
			copy = Task.Factory.StartNew( () =>
			{
				using ( output )
					session.CopyTo( output );
			}, TaskCreationOptions.LongRunning );
			Log.Write( $"speed: trace recording to {file} at {Speedup.SinceStart} ms" );
		}
		catch ( Exception e )
		{
			Log.Write( $"speed: trace not recorded: {e.Message}" );
			session = null;
		}
	}

	/// <summary>
	/// Ends the trace a little after the editor window, off the main thread.
	/// </summary>
	internal static void StopLater()
	{
		if ( session is null )
			return;
		_ = Task.Run( async () =>
		{
			try
			{
				await Task.Delay( 3000 );
				using var stop = Connect();
				stop.Write( Message( 0x02, 0x01, BitConverter.GetBytes( sessionId ) ) );
				Response( stop );
				await copy.WaitAsync( TimeSpan.FromSeconds( 60 ) );
				Log.Write( "speed: trace recorded" );
			}
			catch ( Exception e )
			{
				Log.Write( $"speed: trace could not be stopped: {e.Message}" );
			}
		} );
	}

	static Stream Connect()
	{
		var pid = Environment.ProcessId;
		if ( OperatingSystem.IsWindows() )
		{
			var pipe = new NamedPipeClientStream( ".", $"dotnet-diagnostic-{pid}", PipeDirection.InOut );
			pipe.Connect( 3000 );
			return pipe;
		}

		var path = Directory.GetFiles( Path.GetTempPath(), $"dotnet-diagnostic-{pid}-*-socket" ).FirstOrDefault()
			?? throw new FileNotFoundException( "no diagnostics socket" );
		var socket = new Socket( AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified );
		socket.Connect( new UnixDomainSocketEndPoint( path ) );
		return new NetworkStream( socket, ownsSocket: true );
	}

	// EventPipe CollectTracing2: buffer size, nettrace format, rundown, providers.
	static byte[] CollectTracing()
	{
		var body = new MemoryStream();
		var w = new BinaryWriter( body );
		w.Write( 256u ); // circular buffer, MB
		w.Write( 1u ); // NetTrace
		w.Write( (byte)1 ); // rundown at the end: method names
		w.Write( 2u );
		Provider( w, "Microsoft-DotNETCore-SampleProfiler", 0, 5 );
		Provider( w, "Microsoft-Windows-DotNETRuntime", RuntimeKeywords, 4 );
		w.Flush();
		return Message( 0x02, 0x03, body.ToArray() );
	}

	static void Provider( BinaryWriter w, string name, ulong keywords, uint level )
	{
		w.Write( keywords );
		w.Write( level );
		String( w, name );
		w.Write( 0u ); // no filter
	}

	static void String( BinaryWriter w, string value )
	{
		w.Write( (uint)(value.Length + 1) );
		w.Write( Encoding.Unicode.GetBytes( value + "\0" ) );
	}

	static byte[] Message( byte commandSet, byte command, byte[] payload )
	{
		var message = new byte[20 + payload.Length];
		Encoding.ASCII.GetBytes( "DOTNET_IPC_V1\0" ).CopyTo( message, 0 );
		BitConverter.GetBytes( (ushort)message.Length ).CopyTo( message, 14 );
		message[16] = commandSet;
		message[17] = command;
		payload.CopyTo( message, 20 );
		return message;
	}

	// The server's answer: OK (command set 0xFF, id 0x00) and its payload, or why not.
	static byte[] Response( Stream stream )
	{
		var header = new byte[20];
		stream.ReadExactly( header );
		var payload = new byte[BitConverter.ToUInt16( header, 14 ) - 20];
		stream.ReadExactly( payload );
		if ( header[16] != 0xFF || header[17] != 0x00 )
			throw new InvalidOperationException( $"the runtime refused (error 0x{(payload.Length >= 4 ? BitConverter.ToUInt32( payload ) : 0):X})" );
		return payload;
	}
}
